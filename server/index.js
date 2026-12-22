#!/usr/bin/env node
/*
  SOLIDWORKS Composer MCP server (v1.3.2)
  - No npm dependencies: speaks MCP (JSON-RPC 2.0, newline-delimited) over stdio itself.
  - Drives SOLIDWORKS Composer on Windows through COM (ProgID DSComposer.Application) via one
    persistent PowerShell process (keeps the COM connection, and so the Composer window, alive).
*/
'use strict';
const path = require('path');
const { spawn } = require('child_process');

const SERVER_INFO = { name: 'composer-mcp', version: '1.3.2' };
const HOST_PS = path.join(__dirname, 'ps', 'host.ps1');
const TIMEOUT_MS = 15 * 60 * 1000;
const MARK = '@@CRMCP@@';

// ---------- persistent PowerShell host ----------
// One long-lived PowerShell keeps the Composer COM object alive between tool calls.
let host = null;          // { child, buffer, pending: Map }
let nextId = 1;
let queue = Promise.resolve();

function startHost() {
  const child = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-STA',
    '-ExecutionPolicy', 'Bypass', '-File', HOST_PS], { windowsHide: true });
  const h = { child, buffer: '', pending: new Map(), stderr: '' };
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    h.buffer += chunk;
    let idx;
    while ((idx = h.buffer.indexOf('\n')) >= 0) {
      const line = h.buffer.slice(0, idx).trim();
      h.buffer = h.buffer.slice(idx + 1);
      const at = line.indexOf(MARK);
      if (at < 0) continue; // stray output of a user script
      let msg;
      try { msg = JSON.parse(Buffer.from(line.slice(at + MARK.length), 'base64').toString('utf8')); } catch (e) { continue; }
      const p = h.pending.get(msg.id);
      if (p) { h.pending.delete(msg.id); p.resolve(msg.result); }
    }
  });
  child.stderr.on('data', (d) => { h.stderr = (h.stderr + d).slice(-4000); });
  const fail = (why) => {
    for (const p of h.pending.values()) p.resolve({ ok: false, error: why + (h.stderr ? '\n' + h.stderr.trim() : '') });
    h.pending.clear();
    if (host === h) host = null;
  };
  child.on('error', (e) => fail('Could not start PowerShell: ' + e.message));
  child.on('close', (code) => fail('PowerShell host stopped (exit ' + code + ').'));
  return h;
}

function sendToHost(args) {
  if (!host) host = startHost();
  const h = host;
  const id = nextId++;
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (h.pending.has(id)) {
        h.pending.delete(id);
        resolve({ ok: false, error: 'Timed out after ' + (TIMEOUT_MS / 60000) + ' minutes; PowerShell host restarted (Composer connection lost).' });
        try { h.child.kill(); } catch (e) { /* ignore */ }
      }
    }, TIMEOUT_MS);
    h.pending.set(id, { resolve: (r) => { clearTimeout(timer); resolve(r); } });
    const payload = Buffer.from(JSON.stringify(Object.assign({ id }, args)), 'utf8').toString('base64');
    h.child.stdin.write(payload + '\n');
  });
}

// Calls run one at a time: Composer's COM server is single-threaded
function runInComposer(args, runner) {
  const exec = runner || sendToHost;
  const p = queue.then(() => exec(args));
  queue = p.catch(() => {});
  return p;
}

const TOOLS = [
  {
    name: 'status',
    description: 'Check or start the connection with SOLIDWORKS Composer. With start=true the MCP opens its own Composer window and keeps it connected; ' +
      'a Composer started by hand cannot be reached. Returns version, open documents, the active one and any open Composer dialogs (title | text | buttons).',
    inputSchema: {
      type: 'object',
      properties: { start: { type: 'boolean', description: 'Open a connected Composer window if none is connected. Default false.' } }
    }
  },
  {
    name: 'open',
    description: 'Open a file in the connected Composer (starts Composer if needed). .smg/.smgXml/.smgProj open directly. CAD files (.stp/.step, .igs, .ipt, .sldprt, ...) ' +
      'are imported through File > Open, because the COM Open() refuses them: the MCP fills in the file name, the import profile (STEP for .stp/.step) and puts Refinement on high quality. ' +
      'An imported CAD document is still named .stp: run setup_document, then save_smg (a plain Save() would try to write STEP and Composer shows "Not a supported format").',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Absolute Windows path of the file.' },
        import_profile: { type: 'string', description: 'Import profile name in the Open dialog. Default "STEP" for .stp/.step, otherwise the current one.' },
        refinement: { type: 'string', enum: ['high', 'keep'], description: 'Refinement slider: high (default) or keep the current setting.' }
      },
      required: ['path']
    }
  },
  {
    name: 'save_smg',
    description: 'Save the active document as .smg (SaveSMG). Default: same folder and name as the current file with .smg. ' +
      'An imported CAD document (.stp, ...) is closed and reopened from the .smg, so later saves and exports use the .smg.',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Absolute .smg path. Default: current file name with .smg.' },
        reopen: { type: 'boolean', description: 'Reopen an imported CAD document from the .smg. Default true.' }
      }
    }
  },
  {
    name: 'setup_document',
    description: 'Apply base settings for technical illustrations to the active document in one call: render mode Flat Technical, orthographic camera, vertical axis (default Y+), ' +
      'all parts white, white background and foot colour, no gradient, ground grid, ground shadows or ground (environment). ' +
      'Optionally set the camera: view_dir = direction from target to eye plus up vector, or like_view = copy them from a view in an orientations JSON ' +
      '({"views":[{"view":name, "view_dir":[x,y,z], "up":[x,y,z]}]}), or align_camera = CrRibbonCommand number (30-33 = the 3/4 presets). Ends with Zoom Fit All; view_name also creates a view (it stores camera, vertical axis and background; the render mode is not kept in a view, so run setup_document again after reopening).',
    inputSchema: {
      type: 'object',
      properties: {
        vertical_axis: { type: 'string', enum: ['X', 'Y', 'Z'], description: 'Vertical axis. Default Y (Inventor models).' },
        white: { type: 'boolean', description: 'Make all parts white (255,255,255). Default true.' },
        view_dir: { type: 'array', items: { type: 'number' }, description: 'Direction from target to eye [x,y,z], e.g. [0.577,0.577,-0.577].' },
        up: { type: 'array', items: { type: 'number' }, description: 'Up vector [x,y,z]; made perpendicular to view_dir. Default [0,1,0].' },
        like_view: { type: 'string', description: 'Copy view_dir and up from this view in orientations_file.' },
        orientations_file: { type: 'string', description: 'JSON with the orientations, e.g. C:\\Projects\\orientations.json.' },
        align_camera: { type: 'number', description: 'CrRibbonCommand to run instead, e.g. 32 = 3/4 X- Y- Z+.' },
        view_name: { type: 'string', description: 'Create a view with this name afterwards (the export file name).' }
      }
    }
  },
  {
    name: 'api_reference',
    description: 'Return the full Composer COM API from its type library: IApplication and IDocument methods with parameter names and types, and all enums ' +
      '(CrRender, CrRibbonCommand, CrWorkShop, ...). Read this before writing run_script code.',
    inputSchema: { type: 'object', properties: {} }
  },
  {
    name: 'run_script',
    description: 'Run PowerShell code in the persistent session. Predefined: $app (connected DSComposer.Application or $null) and $doc (active document or $null). ' +
      'Dialogs Composer opens during the script are reported in "dialogs"; message boxes with only OK are acknowledged after 2.5 s, "The current view has changed" (Update/Save/Don\'t Save) is answered with Don\'t Save, others (Yes/No/Cancel) are left for the user. ' +
      'Variables you set with $global: persist between calls. Output is returned as JSON; COM objects come back as "[COM object]". ' +
      'Enums are plain integers, e.g. $doc.RenderMode = 3 (Flat Technical), $app.RunRibbonCommand(32) (3/4 X- Y- Z+).',
    inputSchema: {
      type: 'object',
      properties: { code: { type: 'string', description: 'PowerShell code to run.' } },
      required: ['code']
    }
  },
  {
    name: 'export_svg',
    description: 'Export SVG files through the Technical Illustration workshop (the COM API itself cannot write vector files). ' +
      'Uses the Technical Illustration profile you name (prefix match), or the one currently selected. ' +
      'Default: every view of the active document as <viewname>.svg (Multiple > Views). Give view for one view, or views for a list. ' +
      'Existing files with the same name are replaced only after the export has finished; if it fails they stay as they were. Composer must have been started by this MCP (status start=true / open).',
    inputSchema: {
      type: 'object',
      properties: {
        folder: { type: 'string', description: 'Absolute Windows output folder; created if missing.' },
        profile: { type: 'string', description: 'Technical Illustration profile name (prefix match), e.g. "Default".' },
        view: { type: 'string', description: 'Export only this view (name as in the Views pane).' },
        views: { type: 'array', items: { type: 'string' }, description: 'Export only these views, one by one.' },
        timeout_s: { type: 'number', description: 'Maximum seconds to wait for Composer to finish. Default 600.' }
      },
      required: ['folder']
    }
  },
  {
    name: 'list_views',
    description: 'List the views of the active document in Views-pane order: index (0-based, as CreateView positions), name and ident. Optional filter = regex on the name.',
    inputSchema: { type: 'object', properties: { filter: { type: 'string', description: 'Regular expression on the view name, e.g. "^04".' } } }
  },
  {
    name: 'goto_view',
    description: 'Go to a view by name and put the render mode back on Flat Technical (a view does not store it). "The current view has changed" is answered with Don\'t Save.',
    inputSchema: { type: 'object', properties: { name: { type: 'string' }, flat_technical: { type: 'boolean', description: 'Set Flat Technical afterwards. Default true.' } }, required: ['name'] }
  },
  {
    name: 'create_view',
    description: 'Create a new view without touching existing ones: optionally start from an existing view (visibility, colours, positions), set the camera (direction = front/back/left/right/top/bottom, or view_dir + up), Zoom Fit All, Flat Technical, and insert it after a named view. ' +
      'Refuses a name that already exists. "The current view has changed" dialogs are answered with Don\'t Save, so the start view stays as it was. Save the document afterwards (run_script $doc.Save()).',
    inputSchema: {
      type: 'object',
      properties: {
        name: { type: 'string', description: 'New view name (= SVG file name).' },
        from_view: { type: 'string', description: 'Go to this view first and copy its state.' },
        direction: { type: 'string', enum: ['front', 'back', 'left', 'right', 'top', 'bottom'], description: 'Orthographic camera along a world axis with Y up: front = looking from +Z, back = from -Z, right = from +X, left = from -X.' },
        view_dir: { type: 'array', items: { type: 'number' }, description: 'Direction from target to eye [x,y,z]; overrides direction.' },
        up: { type: 'array', items: { type: 'number' }, description: 'Up vector; default [0,1,0].' },
        zoom_fit: { type: 'boolean', description: 'Zoom Fit All before creating. Default true.' },
        after: { type: 'string', description: 'Insert directly after this view.' },
        position: { type: 'number', description: '0-based position instead of after. Default 0.' }
      },
      required: ['name']
    }
  },
  {
    name: 'update_view',
    description: 'Store the current camera, visibility and properties in an existing view (Update View). Only for a view you mean to change.',
    inputSchema: { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] }
  },
  {
    name: 'rename_view',
    description: 'Rename a view (refuses a name that already exists).',
    inputSchema: { type: 'object', properties: { name: { type: 'string' }, new_name: { type: 'string' } }, required: ['name', 'new_name'] }
  },
  {
    name: 'delete_view',
    description: 'Delete a view by name. Not undoable through the API: keep a backup of the .smg first.',
    inputSchema: { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] }
  },
  {
    name: 'diagnose',
    description: 'Troubleshoot: Composer COM registration in the registry, running Composer processes and whether this MCP is connected.',
    inputSchema: { type: 'object', properties: {} }
  }
];

async function callTool(name, args, runner) {
  args = args || {};
  if (name === 'status') return runInComposer({ action: 'status', start: !!args.start }, runner);
  if (name === 'open') {
    if (!args.path || typeof args.path !== 'string') throw new Error('path is required');
    return runInComposer({ action: 'open', path: args.path, import_profile: (typeof args.import_profile === 'string') ? args.import_profile : null,
      refinement: args.refinement || null }, runner);
  }
  if (name === 'save_smg') return runInComposer({ action: 'save_smg', path: args.path || null, reopen: args.reopen === false ? false : true }, runner);
  if (name === 'setup_document') {
    return runInComposer({ action: 'setup_document', vertical_axis: args.vertical_axis || null, white: args.white === false ? false : true,
      view_dir: Array.isArray(args.view_dir) ? args.view_dir : null, up: Array.isArray(args.up) ? args.up : null,
      like_view: args.like_view || null, orientations_file: args.orientations_file || null,
      align_camera: (typeof args.align_camera === 'number') ? args.align_camera : null, view_name: args.view_name || null }, runner);
  }
  if (name === 'api_reference') return runInComposer({ action: 'api_reference' }, runner);
  if (name === 'diagnose') return runInComposer({ action: 'diagnose' }, runner);
  if (name === 'export_svg') {
    if (!args.folder || typeof args.folder !== 'string') throw new Error('folder is required');
    return runInComposer({ action: 'export_svg', folder: args.folder, profile: args.profile || null, view: args.view || null,
      views: Array.isArray(args.views) && args.views.length ? args.views : null, timeout_s: args.timeout_s || null }, runner);
  }
  const viewActions = ['list_views', 'goto_view', 'create_view', 'update_view', 'rename_view', 'delete_view'];
  if (viewActions.includes(name)) {
    const need = { goto_view: ['name'], create_view: ['name'], update_view: ['name'], rename_view: ['name', 'new_name'], delete_view: ['name'] }[name] || [];
    for (const k of need) if (!args[k] || typeof args[k] !== 'string') throw new Error(k + ' is required');
    const a = { action: name };
    for (const k of ['name', 'new_name', 'filter', 'from_view', 'direction', 'after']) if (typeof args[k] === 'string' && args[k]) a[k] = args[k];
    for (const k of ['view_dir', 'up']) if (Array.isArray(args[k])) a[k] = args[k];
    if (typeof args.position === 'number') a.position = args.position;
    if (args.zoom_fit === false) a.zoom_fit = false;
    if (args.flat_technical === false) a.flat_technical = false;
    return runInComposer(a, runner);
  }
  if (name === 'run_script') {
    if (!args.code || typeof args.code !== 'string') throw new Error('code is required');
    return runInComposer({ action: 'run_script', code: args.code }, runner);
  }
  throw new Error('Unknown tool: ' + name);
}

function createServer(options) {
  const runner = (options && options.runner) || null;
  const send = (options && options.send) || ((msg) => process.stdout.write(JSON.stringify(msg) + '\n'));

  async function handle(msg) {
    const { id, method, params } = msg;
    const isRequest = id !== undefined && id !== null;
    const reply = (result) => isRequest && send({ jsonrpc: '2.0', id, result });
    const fail = (code, message) => isRequest && send({ jsonrpc: '2.0', id, error: { code, message } });

    switch (method) {
      case 'initialize':
        return reply({
          protocolVersion: (params && params.protocolVersion) || '2025-06-18',
          capabilities: { tools: { listChanged: false } },
          serverInfo: SERVER_INFO,
          instructions: 'Controls SOLIDWORKS Composer on this Windows PC through its COM API. Start with status (start=true), then open (CAD files are imported via File > Open). For a new part: open the STEP, setup_document (base settings + camera + view_name), save_smg, export_svg. Use list_views/create_view/goto_view/update_view for views (they answer \"view has changed\" with Don\'t Save). Read api_reference before run_script.'
        });
      case 'ping':
        return reply({});
      case 'tools/list':
        return reply({ tools: TOOLS });
      case 'tools/call': {
        try {
          const result = await callTool(params && params.name, params && params.arguments, runner);
          return reply({ content: [{ type: 'text', text: JSON.stringify(result, null, 2) }], isError: !!(result && result.ok === false) });
        } catch (e) {
          return reply({ content: [{ type: 'text', text: 'Error: ' + e.message }], isError: true });
        }
      }
      default:
        if (method && method.startsWith('notifications/')) return;
        return fail(-32601, 'Method not found: ' + method);
    }
  }
  return { handle };
}

function main() {
  process.stderr.write('[composer-mcp] server ' + SERVER_INFO.version + ' listening on stdio\n');
  const server = createServer();
  let buffer = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (chunk) => {
    buffer += chunk;
    let idx;
    while ((idx = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, idx).trim();
      buffer = buffer.slice(idx + 1);
      if (!line) continue;
      let msg;
      try { msg = JSON.parse(line); } catch (e) {
        process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Parse error' } }) + '\n');
        continue;
      }
      server.handle(msg).catch((e) => process.stderr.write(String(e && e.stack || e) + '\n'));
    }
  });
}

module.exports = { createServer, callTool, TOOLS };
if (!process.env.COMPOSER_MCP_NO_MAIN) main();
