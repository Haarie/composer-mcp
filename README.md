# SOLIDWORKS Composer MCP

An [MCP](https://modelcontextprotocol.io) server that lets an AI assistant (Claude Desktop or any other MCP client) drive **SOLIDWORKS Composer** on a Windows PC through Composer's COM API: open files, inspect the full API, and run PowerShell scripts against the open document.

No npm dependencies: a small Node.js server speaks MCP over stdio and forwards each call to one persistent PowerShell process that holds the COM connection.

## Tools

| Tool | What it does |
|---|---|
| `status` | Check the connection; with `start: true` starts a Composer window connected to the MCP. Returns version, open documents, the active one and any open Composer dialogs. |
| `open` | Open a file. `.smg`/`.smgXml`/`.smgProj` open directly; CAD files (`.stp`/`.step`, `.igs`, `.ipt`, `.sldprt`, ...) are imported through *File > Open*, with the file name, the import profile (STEP for `.stp`/`.step`) and the refinement slider (high) filled in. Starts Composer if needed. |
| `save_smg` | Save the active document as `.smg` (`SaveSMG`). An imported CAD document is reopened from the `.smg`, so a later `Save()` does not try to write STEP. |
| `setup_document` | Base settings for technical illustrations in one call: Flat Technical, orthographic camera, vertical axis, all parts white, white background and foot colour, no gradient/grid/shadows/ground. Optional camera direction (`view_dir` + `up`, or `like_view` from an orientations JSON, or an `align_camera` preset), Zoom Fit All and a new view (`view_name`). |
| `api_reference` | The complete Composer COM API, read from its type library: `IApplication` and `IDocument` members with parameter types, and all enums. |
| `run_script` | Run PowerShell in the persistent session, with `$app` (application) and `$doc` (active document) predefined. Dialogs that appear meanwhile are listed in `dialogs`; message boxes with only *OK* are acknowledged after 2.5 s, *The current view has changed* (Update / Save / Don't Save) is answered with *Don't Save*, other questions (Yes/No/Cancel) are left alone. |
| `export_svg` | Export SVG files through the Technical Illustration workshop: all views (`<viewname>.svg`), one `view` or a list of `views`, with an optional workshop `profile`. Existing files are replaced only after the export has finished. |
| `list_views` | The views of the active document in Views-pane order: index (0-based, as `CreateView` positions), name and ident. Optional `filter` (regex on the name). |
| `goto_view` | Go to a view by name and set Flat Technical again (a view does not store the render mode). |
| `create_view` | Create a new view without touching existing ones: optionally start `from_view`, set the camera (`direction` front/back/left/right/top/bottom, or `view_dir` + `up`), Zoom Fit All, and insert it `after` a named view. Refuses an existing name. |
| `update_view` | Store the current camera, visibility and properties in an existing view. |
| `rename_view` / `delete_view` | Rename or delete a view by name. |
| `diagnose` | COM registration, running Composer processes and connection state. |

Example `run_script` code:

```powershell
$doc.RenderMode = 3              # Flat Technical
$app.RunRibbonCommand(32)        # Align camera 3/4 X- Y- Z+
$doc.SetPropertySet('<CLitSelection Name="" Ident="-1">ARoot.APart#</CLitSelection>',
  '<CLitPropertySet><Actor.Name Value="New name"></Actor.Name></CLitPropertySet>')
$doc.Save()
```

Enums are plain integers; methods that return a document return a wrapped object, so `$app.Open($path).FileName` works.

Typical flow for a new part:

```json
{ "tool": "open", "path": "C:\\Parts\\bracket.stp" }
{ "tool": "setup_document", "view_dir": [0.577, 0.577, -0.577], "up": [-0.408, 0.816, 0.408], "view_name": "bracket" }
{ "tool": "save_smg" }
{ "tool": "export_svg", "folder": "C:\\Exports", "view": "bracket" }
```

Note: a view stores camera, vertical axis and background, but not the render mode; run `setup_document` again after reopening a file.

## SVG export

Composer's COM API can save raster images (`SaveImage`, `SaveImageUsingProfile` with `.png`/`.jpg`) but has no call for vector output: `SaveImageUsingProfile` with a `.svg` path returns `False`. `export_svg` therefore drives the Technical Illustration workshop itself with Win32 messages: it opens the workshop, selects the profile in the profile list, ticks *Multiple > Views* (or unticks it for a single view), presses the workshop's *Save As...* toolbar button, fills in the save dialog with a new, empty staging folder (under `%USERPROFILE%\.composer-export`, so Windows never asks to overwrite) and waits until the files are complete. Only then are they swapped into the requested folder; if the export fails, existing files stay as they were. It does not move the mouse or need keyboard focus.

```json
{ "folder": "C:\\Exports\\Steps", "profile": "Default" }
{ "folder": "C:\\Exports\\Steps", "view": "Step 03" }
```

## Why this exists: Composer's broken IDispatch

Composer registers as `DSComposer.Application`, but its `IDispatch` does not resolve any member: late-bound calls such as `$app.Open(...)` from PowerShell, VBScript or Python `win32com` fail with `DISP_E_UNKNOWNNAME`, and calls by DISPID fail with `DISP_E_MEMBERNOTFOUND`.

`IApplication` and `IDocument` are, however, **dual** interfaces, and `QueryInterface` for them succeeds. On first use this MCP builds an interop assembly in memory from the type library inside `composer.exe` (`TypeLibConverter`, see `server/ps/interop.cs`) and calls every member through the vtable. `server/ps/host.ps1` wraps the COM objects in PowerShell objects so scripts keep the familiar `$app.Method()` / `$doc.Property = x` syntax.

## Requirements

- Windows with SOLIDWORKS Composer installed (tested with Composer 2026, version 7.13.5)
- Composer registered for COM: run `composer.exe /regserver` once as administrator if `diagnose` reports it missing
- Windows PowerShell 5.1 (included in Windows) and Node.js 16+ (Claude Desktop ships its own)

## Installation

**Claude Desktop:** download the `.mcpb` file from the [Releases](../../releases) page, then in Claude go to Settings → Developer → Extensions → *Install Extension*, choose the `.mcpb` file and install it.

**Build the `.mcpb` yourself:** zip `manifest.json` and the `server` folder (with the zip root at this folder) and rename the zip to `composer-mcp.mcpb`.

**Other MCP clients:**

```json
{
  "mcpServers": {
    "composer": { "command": "node", "args": ["C:\\path\\to\\composer-mcp\\server\\index.js"] }
  }
}
```

## Notes

- Composer asks *The current view has changed ... update it or save your changes in a new view?* when a view is opened or the document saved after the camera or render mode changed. During MCP calls this is answered with *Don't Save*, so no view is overwritten and no *View N* is added; your own work in Composer is not affected.

- Composer does not register in the Running Object Table, so a Composer you started by hand cannot be reached. Use `status` with `start: true`, then `open`.
- All COM clients share one Composer process. Two MCP sessions (or this MCP and another tool) connected at the same time control the same window and the same active document.
- Calls run one at a time; a call times out after 15 minutes, which restarts the PowerShell host.

## Tests

`test/export.tests.ps1` tests the SVG export against a simulated Composer window (no Composer needed): `powershell -NoProfile -ExecutionPolicy Bypass -File test\export.tests.ps1`

## License

[MIT](LICENSE)
