# SOLIDWORKS Composer MCP 1.2.0 - open/import, save as .smg, Technical-illustration base settings, dialog watching.

$global:CrCadExtensions = @('.stp','.step','.igs','.iges','.sat','.x_t','.x_b','.jt','.ipt','.iam','.sldprt','.sldasm',
  '.catpart','.catproduct','.prt','.asm','.3dxml','.stl','.obj','.wrl','.vrml','.3ds','.ifc','.3mf','.par','.psm')

function global:Initialize-CrDlg {
  if (-not ('CrDlg' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition (Get-Content -Raw (Join-Path $global:CrPsRoot 'dialogs.cs'))
  }
}

function global:Get-CrComposerPid($app) {
  Initialize-CrDlg
  return [CrDlg]::ProcessOf([IntPtr]([int64]$app.MainWindowHandle))
}

function global:Get-CrOpenDialogs($app) {
  try { $cpid = Get-CrComposerPid $app } catch { return @() }
  return @([CrDlg]::Dialogs($cpid) | ForEach-Object { [CrDlg]::Describe($_) })
}

function global:Start-CrDialogWatch($app) {
  try { $cpid = Get-CrComposerPid $app; return [CrDialogWatcher]::Start($cpid, 2500) } catch { return $null }
}

# Open a file. .smg & co. go through IApplication.Open; CAD formats (STEP, ...) are imported through
# File > Open with the import profile and refinement filled in, because Open() refuses them.
function global:Invoke-CrOpen($app, $A) {
  $path = [string]$A.path
  if (-not (Test-Path -LiteralPath $path)) { throw "File not found: $path" }
  $ext = [IO.Path]::GetExtension($path).ToLower()
  $isCad = $global:CrCadExtensions -contains $ext
  if (-not $isCad) {
    $d = $app.Open($path)
    if ($null -ne $d) {
      try { $null = $app.SetActiveDocument($d) } catch { }
      return [ordered]@{ ok = $true; fileName = [string]$d.FileName; via = 'Open' }
    }
  }
  Initialize-CrDlg
  $profile = if ($null -ne $A.import_profile) { [string]$A.import_profile } elseif ($ext -in @('.stp','.step')) { 'STEP' } else { '' }
  $high = -not ($A.refinement -eq 'keep')
  $cpid = Get-CrComposerPid $app
  $before = @(); try { $n = $app.GetDocumentCount(); for ($i = 1; $i -le $n; $i++) { $before += [string]$app.GetDocument($i).FileName } } catch { }
  $helper = [CrOpenHelper]::Start($cpid, $path, $profile, $high, 600000)
  $null = $app.RunRibbonCommand(1)          # File > Open; returns when the dialog has closed
  $log = @($helper.Wait(15000))
  $d = $null; try { $d = $app.GetActiveDocument() } catch { }
  $name = $null; if ($d) { $name = [string]$d.FileName }
  $ok = ($null -ne $name) -and ($name -ieq $path -or -not ($before -contains $name))
  $res = [ordered]@{ ok = $ok; fileName = $name; via = 'File > Open dialog'; importProfile = $profile; refinementHigh = $high; log = $log }
  if (-not $ok) { $res['error'] = 'The import did not produce a new document; see log.' }
  elseif ($isCad) { $res['note'] = 'Imported CAD file: run setup_document, then save_smg (Save() would try to write the CAD format).' }
  return $res
}

# Save as .smg; an imported CAD document is then reopened from the .smg so later saves go there.
function global:Invoke-CrSaveSmg($app, $A) {
  $doc = $app.GetActiveDocument()
  if ($null -eq $doc) { throw 'No document is open in Composer.' }
  $cur = [string]$doc.FileName
  $path = if ($A.path) { [string]$A.path } else { [IO.Path]::ChangeExtension($cur, '.smg') }
  if ([IO.Path]::GetExtension($path).ToLower() -ne '.smg') { throw 'path must end in .smg' }
  $null = New-Item -ItemType Directory -Force -Path ([IO.Path]::GetDirectoryName($path))
  $ok = [bool]$doc.SaveSMG($path, '')
  if (-not $ok) { return [ordered]@{ ok = $false; error = "SaveSMG failed for $path" } }
  $reopened = $false
  if ([IO.Path]::GetExtension($cur).ToLower() -ne '.smg' -and $A.reopen -ne $false) {
    $null = $doc.Close($false)
    $d = $app.Open($path)
    if ($d) { try { $null = $app.SetActiveDocument($d) } catch { }; $reopened = $true }
  }
  $active = $null; try { $active = [string]$app.GetActiveDocument().FileName } catch { }
  return [ordered]@{ ok = $true; savedAs = $path; reopened = $reopened; activeDocument = $active }
}

function global:Get-CrVec($v, [string]$what) {
  $a = @($v | ForEach-Object { [double]$_ })
  if ($a.Count -ne 3) { throw "$what needs 3 numbers [x,y,z]" }
  $l = [Math]::Sqrt($a[0]*$a[0] + $a[1]*$a[1] + $a[2]*$a[2]); if ($l -eq 0) { throw "$what is zero" }
  return @(($a[0]/$l), ($a[1]/$l), ($a[2]/$l))
}

# Technical-illustration base settings: Flat Technical, orthographic, vertical axis, white parts, white background and foot,
# no gradient/grid/shadows/ground; optional camera direction (eye minus target + up) and a new view.
function global:Invoke-CrSetup($app, $A) {
  $doc = $app.GetActiveDocument()
  if ($null -eq $doc) { throw 'No document is open in Composer.' }
  $log = @()
  $doc.RenderMode = 3; $log += 'render: Flat Technical'
  $axis = if ($A.vertical_axis) { ([string]$A.vertical_axis).ToUpper() } else { 'Y' }
  $vmap = @{ 'X' = 0; 'Y' = 1; 'Z' = 2 }
  if (-not $vmap.ContainsKey($axis)) { throw 'vertical_axis must be X, Y or Z' }
  $vp = '<CLitPropertySet><Navigator.Camera.Vertical Value="' + $vmap[$axis] + '"></Navigator.Camera.Vertical>' +
    '<Viewport.Bk.Color R="255" G="255" B="255"></Viewport.Bk.Color><Viewport.BkFoot.Color R="255" G="255" B="255"></Viewport.BkFoot.Color>' +
    '<Viewport.BkGradient Value="0"></Viewport.BkGradient><Viewport.BkDynamicGradient Value="0"></Viewport.BkDynamicGradient>' +
    '<Viewport.Render.GroundGrid Value="0"></Viewport.Render.GroundGrid><Viewport.Render.GroundShadows Value="0"></Viewport.Render.GroundShadows>' +
    '<Viewport.Render.Mode Value="3"></Viewport.Render.Mode></CLitPropertySet>'
  $log += 'viewport (vertical ' + $axis + '+, white background/foot, no grid/shadow): ' + [bool]$doc.SetViewport($vp)
  try { $doc.SetVisibility('<CLitSelection Name="" Ident="-1">CLitActorGroundId#</CLitSelection>', 2, 0); $log += 'ground hidden' } catch { $log += 'ground: ' + $_.Exception.Message }
  if ($A.white -ne $false) {
    $root = $doc.GetAssyRoot()
    $log += 'all parts white: ' + [bool]$doc.SetPropertySet($root, '<CLitPropertySet><Actor.Color R="255" G="255" B="255"></Actor.Color></CLitPropertySet>')
  }
  $dir = $null; $up = $null
  if ($A.like_view) {
    $f = if ($A.orientations_file) { [string]$A.orientations_file } else { throw 'like_view needs orientations_file' }
    $j = Get-Content -Raw -Encoding UTF8 -LiteralPath $f | ConvertFrom-Json
    $v = @($j.views | Where-Object { $_.view -eq [string]$A.like_view }) | Select-Object -First 1
    if (-not $v) { throw "View '$($A.like_view)' not in $f" }
    $dir = if ($v.view_dir) { $v.view_dir } else { $v.kijkrichting_oog_min_doel }; $up = if ($v.up) { $v.up } else { $v.up_vector }
  }
  if ($A.view_dir) { $dir = $A.view_dir }
  if ($A.up) { $up = $A.up }
  if ($dir) {
    $d = Get-CrVec $dir 'view_dir'
    $u = if ($up) { Get-CrVec $up 'up' } else { @(0,1,0) }
    $k = $d[0]*$u[0] + $d[1]*$u[1] + $d[2]*$u[2]                                   # make up perpendicular to view_dir
    $u = Get-CrVec @(($u[0]-$k*$d[0]), ($u[1]-$k*$d[1]), ($u[2]-$k*$d[2])) 'up'
    $f = @((-$d[0]), (-$d[1]), (-$d[2]))                                         # camera looks along -view_dir
    $r = @(($f[1]*$u[2]-$f[2]*$u[1]), ($f[2]*$u[0]-$f[0]*$u[2]), ($f[0]*$u[1]-$f[1]*$u[0]))
    $doc.ZoomFitAll()
    $cam = [string]$doc.GetCamera()
    $m = [regex]::Match($cam, '<Pivot><Origin X="([^"]+)" Y="([^"]+)" Z="([^"]+)"')
    $p = if ($m.Success) { @([double]$m.Groups[1].Value, [double]$m.Groups[2].Value, [double]$m.Groups[3].Value) } else { @(0,0,0) }
    $dist = 1000
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $fmt = { param($a) 'X="' + $a[0].ToString('R', $inv) + '" Y="' + $a[1].ToString('R', $inv) + '" Z="' + $a[2].ToString('R', $inv) + '"' }
    $eye = @(($p[0]+$d[0]*$dist), ($p[1]+$d[1]*$dist), ($p[2]+$d[2]*$dist))
    $axes = '<VX ' + (& $fmt $r) + '></VX><VY ' + (& $fmt $u) + '></VY>'
    $xml = '<CLitPropertySet><Navigator.Camera.Location><Frame><Origin ' + (& $fmt $eye) + '></Origin>' + $axes + '</Frame><Pivot><Origin ' + (& $fmt $p) + '></Origin>' + $axes +
      '</Pivot></Navigator.Camera.Location><Navigator.Camera.Proj.Persp Value="0"></Navigator.Camera.Proj.Persp></CLitPropertySet>'
    $log += 'camera view_dir ' + (($d | ForEach-Object { [math]::Round($_, 3) }) -join ',') + ' up ' + (($u | ForEach-Object { [math]::Round($_, 3) }) -join ',') + ': ' + [bool]$doc.SetCamera($xml)
  } elseif ($null -ne $A.align_camera) {
    $null = $app.RunRibbonCommand([int]$A.align_camera); $log += 'align camera command ' + $A.align_camera
  }
  $log += 'orthographic: ' + [bool]$doc.SetCamera('<CLitPropertySet><Navigator.Camera.Proj.Persp Value="0"></Navigator.Camera.Proj.Persp></CLitPropertySet>')
  $doc.ZoomFitAll(); $log += 'zoom fit all'
  if ($A.view_name) { $log += 'view ' + $A.view_name + ': ' + [bool]$doc.CreateView([string]$A.view_name, 0) }
  return [ordered]@{ ok = $true; document = [string]$doc.FileName; steps = $log }
}
