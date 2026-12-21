# SOLIDWORKS Composer MCP 1.3.0 - views: list, go to, create (with camera), update, rename, delete.
# Composer's API addresses views by name (GoToView, CreateView, DeleteView, RenameView) or by
# ident (UpdateView, GetAllViews) and has no call that returns view names. list_views exports all
# views to a temporary .smgView (XML) and reads the names from it.

function global:Get-CrDocOrThrow($app) {
  $doc = $app.GetActiveDocument()
  if ($null -eq $doc) { throw 'No document is open in Composer.' }
  return $doc
}

function global:Get-CrViews($doc) {
  $ids = @(([string]$doc.GetAllViews() -replace '<[^>]+>', '') -split '#' | Where-Object { $_ })
  $tmp = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'composer_views_' + [guid]::NewGuid().ToString('N') + '.smgView')
  $names = @{}
  try {
    if ($doc.ExportAllViews($tmp) -and [IO.File]::Exists($tmp)) {
      $t = [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8)
      foreach ($m in [regex]::Matches($t, '<CLitView\b[^>]*>')) {
        $tag = $m.Value
        $i = [regex]::Match($tag, '\bIdent="([^"]*)"'); $n = [regex]::Match($tag, '\bName="([^"]*)"')
        if ($i.Success -and $n.Success -and -not $names.ContainsKey($i.Groups[1].Value)) {
          $names[$i.Groups[1].Value] = [Net.WebUtility]::HtmlDecode($n.Groups[1].Value)
        }
      }
    }
  } finally { try { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } } catch { } }
  $list = @(); $k = 0
  foreach ($id in $ids) { $list += [ordered]@{ index = $k; name = $names[$id]; ident = $id }; $k++ }
  return $list
}

function global:Find-CrView($views, [string]$name) {
  return @($views | Where-Object { $_.name -eq $name }) | Select-Object -First 1
}

# Camera along a viewing direction (target -> eye) with an up vector, around the current pivot.
function global:Set-CrCameraDir($doc, $dir, $up) {
  $d = Get-CrVec $dir 'view_dir'
  $u = if ($up) { Get-CrVec $up 'up' } else { @(0,1,0) }
  $k = $d[0]*$u[0] + $d[1]*$u[1] + $d[2]*$u[2]
  $u = Get-CrVec @(($u[0]-$k*$d[0]), ($u[1]-$k*$d[1]), ($u[2]-$k*$d[2])) 'up'
  $f = @((-$d[0]), (-$d[1]), (-$d[2]))
  $r = @(($f[1]*$u[2]-$f[2]*$u[1]), ($f[2]*$u[0]-$f[0]*$u[2]), ($f[0]*$u[1]-$f[1]*$u[0]))
  $cam = [string]$doc.GetCamera()
  $m = [regex]::Match($cam, '<Pivot><Origin X="([^"]+)" Y="([^"]+)" Z="([^"]+)"')
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $p = if ($m.Success) { @([double]::Parse($m.Groups[1].Value, $inv), [double]::Parse($m.Groups[2].Value, $inv), [double]::Parse($m.Groups[3].Value, $inv)) } else { @(0,0,0) }
  $dist = 6000
  $fmt = { param($a) 'X="' + $a[0].ToString('R', $inv) + '" Y="' + $a[1].ToString('R', $inv) + '" Z="' + $a[2].ToString('R', $inv) + '"' }
  $eye = @(($p[0]+$d[0]*$dist), ($p[1]+$d[1]*$dist), ($p[2]+$d[2]*$dist))
  $axes = '<VX ' + (& $fmt $r) + '></VX><VY ' + (& $fmt $u) + '></VY>'
  $xml = '<CLitPropertySet><Navigator.Camera.Location><Frame><Origin ' + (& $fmt $eye) + '></Origin>' + $axes + '</Frame><Pivot><Origin ' + (& $fmt $p) + '></Origin>' + $axes +
    '</Pivot></Navigator.Camera.Location><Navigator.Camera.Proj.Persp Value="0"></Navigator.Camera.Proj.Persp></CLitPropertySet>'
  return [bool]$doc.SetCamera($xml)
}

$global:CrNamedDirs = @{
  'front' = @(@(0,0,1), @(0,1,0)); 'back' = @(@(0,0,-1), @(0,1,0))
  'right' = @(@(1,0,0), @(0,1,0)); 'left' = @(@(-1,0,0), @(0,1,0))
  'top'   = @(@(0,1,0), @(0,0,-1)); 'bottom' = @(@(0,-1,0), @(0,0,1))
}

function global:Invoke-CrViews($app, $A) {
  $doc = Get-CrDocOrThrow $app
  switch ([string]$A.action) {
    'list_views' {
      $v = Get-CrViews $doc
      if ($A.filter) { $v = @($v | Where-Object { $_.name -match [string]$A.filter }) }
      return [ordered]@{ ok = $true; count = @($v).Count; views = @($v) }
    }
    'goto_view' {
      $name = [string]$A.name
      if (-not (Find-CrView (Get-CrViews $doc) $name)) { throw "View '$name' not found." }
      $r = [bool]$doc.GoToView($name)
      if ($A.flat_technical -ne $false) { $doc.RenderMode = 3 }
      return [ordered]@{ ok = $r; view = $name; renderMode = [int]$doc.RenderMode }
    }
    'create_view' {
      $name = [string]$A.name
      $views = Get-CrViews $doc
      if (Find-CrView $views $name) { throw "A view named '$name' already exists. Use update_view, or another name." }
      $log = @()
      if ($A.from_view) {
        if (-not (Find-CrView $views ([string]$A.from_view))) { throw "View '$($A.from_view)' not found." }
        $log += 'from ' + $A.from_view + ': ' + [bool]$doc.GoToView([string]$A.from_view)
      }
      $doc.RenderMode = 3
      $dir = $null; $up = $null
      if ($A.direction) {
        $key = ([string]$A.direction).ToLower()
        if (-not $global:CrNamedDirs.ContainsKey($key)) { throw 'direction must be front, back, left, right, top or bottom' }
        $dir = $global:CrNamedDirs[$key][0]; $up = $global:CrNamedDirs[$key][1]
      }
      if ($A.view_dir) { $dir = $A.view_dir }
      if ($A.up) { $up = $A.up }
      if ($dir) { $log += 'camera: ' + (Set-CrCameraDir $doc $dir $up) }
      if ($A.zoom_fit -ne $false) { $doc.ZoomFitAll(); $log += 'zoom fit all' }
      $pos = 0
      if ($A.after) {
        $a = Find-CrView $views ([string]$A.after)
        if (-not $a) { throw "View '$($A.after)' (after) not found." }
        $pos = [int]$a.index + 1
      } elseif ($null -ne $A.position) { $pos = [int]$A.position }
      $ok = [bool]$doc.CreateView($name, $pos)
      $log += "create at position $pos" + ': ' + $ok
      $chk = Find-CrView (Get-CrViews $doc) $name
      return [ordered]@{ ok = ($ok -and [bool]$chk); view = $name; index = $(if ($chk) { $chk.index } else { $null }); steps = $log }
    }
    'update_view' {
      $name = [string]$A.name
      $v = Find-CrView (Get-CrViews $doc) $name
      if (-not $v) { throw "View '$name' not found." }
      # UpdateView stores the view but its COM return value is False even on success: report the
      # raw value and count the call as done when it did not throw.
      $raw = $doc.UpdateView([string]$v.ident)
      return [ordered]@{ ok = $true; view = $name; com_result = [bool]$raw; note = 'stored the current camera, visibility and properties in this view' }
    }
    'rename_view' {
      $old = [string]$A.name; $new = [string]$A.new_name
      $views = Get-CrViews $doc
      if (-not (Find-CrView $views $old)) { throw "View '$old' not found." }
      if (Find-CrView $views $new) { throw "A view named '$new' already exists." }
      return [ordered]@{ ok = [bool]$doc.RenameView($old, $new); view = $new }
    }
    'delete_view' {
      $name = [string]$A.name
      if (-not (Find-CrView (Get-CrViews $doc) $name)) { throw "View '$name' not found." }
      $ok = [bool]$doc.DeleteView($name)
      return [ordered]@{ ok = ($ok -and -not (Find-CrView (Get-CrViews $doc) $name)); deleted = $name }
    }
  }
}
