# Tests for server/ps/export.ps1 without Composer: the Win32 helper class is replaced by a simulated
# Composer save dialog. Run: powershell -NoProfile -ExecutionPolicy Bypass -File test\export.tests.ps1
param([int]$Part = 0, [int]$Of = 1)   # run every Of-th test, e.g. -Part 0..2 -Of 3 side by side
$ErrorActionPreference = 'Stop'
$ps = Join-Path (Split-Path $PSScriptRoot) 'server\ps'
$prefix = if ((Get-Content -Raw (Join-Path $ps 'export.ps1')) -match 'Invoke-DocoSvgExport') { 'Doco' } else { 'Cr' }

Add-Type -Language CSharp -TypeDefinition (@'
using System; using System.IO; using System.Collections.Generic; using System.Threading;
public static class PREFIXUi {
  public static string Mode = "good"; public static string[] Views = new string[0];
  public static int Prompts; public static string Target; public static bool Multi; static bool save, confirm;
  public const string Good = "<svg>new</svg>";
  static IntPtr P(int i) { return new IntPtr(i); }
  public static void Reset() { Mode = "good"; Views = new string[0]; Prompts = 0; Target = null; save = confirm = false; }
  public static IntPtr FindChild(IntPtr p, string c, string t, int id) { return t == "Detail view" ? P(11) : t == "Views" ? P(12) : P(0); }
  public static bool IsWindowVisible(IntPtr h) { return true; }
  public static IntPtr GetParent(IntPtr h) { return P(10); }
  public static List<IntPtr> Children(IntPtr p) { return new List<IntPtr> { P(20) }; }
  public static string Class(IntPtr h) { return "ToolbarWindow32"; }
  public static List<string> ToolbarButtons(IntPtr h) { return new List<string> { "0|500|0|Save As...|0,0,10,10" }; }
  public static string Text(IntPtr h) { return h == P(100) ? "Save As" : h == P(200) ? "Confirm Save As" : ""; }
  public static uint ProcessOf(IntPtr h) { return 1; }
  public static void Click(IntPtr h, int x, int y) { }
  public static IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l) {
    if (h == P(12) && m == 0xF0) return P(Multi ? 1 : 0);
    if (h == P(12) && m == 0xF1) Multi = w != P(0);
    return P(0);
  }
  public static IntPtr SendMessageW(IntPtr h, int m, IntPtr w, string s) { if (h == P(101)) Target = s; return P(0); }
  public static List<IntPtr> ProcessDialogs(uint pid) { var r = new List<IntPtr>(); if (save) r.Add(P(100)); if (confirm) r.Add(P(200)); return r; }
  // The modern "Confirm Save As" window has no classic Yes button (id 6), as seen in practice.
  public static IntPtr GetDlgItem(IntPtr h, int id) { return h == P(100) && id == 1152 ? P(101) : h == P(100) && id == 1 ? P(102) : P(0); }
  public static bool PostMessage(IntPtr h, int m, IntPtr w, IntPtr l) {
    if (h == P(10)) save = true;
    if (h == P(102)) {
      if (File.Exists(Target)) { Prompts++; confirm = true; return true; }
      save = false; string dir = Path.GetDirectoryName(Target);
      var names = new List<string>(); if (Multi) foreach (var v in Views) names.Add(Path.Combine(dir, v + ".svg")); else names.Add(Target);
      for (int i = 0; i < names.Count; i++) {
        string f = names[i]; bool last = i == names.Count - 1;
        if (Mode == "nothing") continue;
        if (Mode == "partial" && last) File.WriteAllText(f, "<svg>ne");
        else if (Mode == "slow" && last) { File.WriteAllText(f, "<svg>ne"); new Thread(() => { Thread.Sleep(4000); File.WriteAllText(f, Good); }).Start(); }
        else File.WriteAllText(f, Good);
      }
    }
    return true;
  }
}
'@ -replace 'PREFIX', $prefix)
$ui = [type]($prefix + 'Ui')
. (Join-Path $ps 'export.ps1')

$doc = [pscustomobject]@{} | Add-Member -PassThru ScriptMethod GoToView { param($n) $true }
$app = [pscustomobject]@{ MainWindowHandle = 1; Doc = $doc }
$app | Add-Member ScriptMethod GetActiveDocument { $this.Doc }
$app | Add-Member ScriptMethod GetActiveWorkShop { 7 }

$work = Join-Path ([IO.Path]::GetTempPath()) ('export-tests-' + [guid]::NewGuid().ToString('N'))
$global:ExportStagingRoot = Join-Path $work 'staging'
$script:seen = 0; $script:n = 0; $script:failed = 0
function Export($h) {
  $q = @{ folder = $dir; view = $null; views = $null; profile = $null; timeout_s = 8 }
  foreach ($k in $h.Keys) { $q[$k] = $h[$k] }
  & "Invoke-${prefix}SvgExport" $app ([pscustomobject]$q)
}
function Old([string]$name, [string]$text = '<svg>old</svg>') { $f = Join-Path $dir $name; [IO.File]::WriteAllText($f, $text); (Get-Item -LiteralPath $f).LastWriteTime = (Get-Date).AddDays(-1) }
function Read1([string]$name) { [IO.File]::ReadAllText((Join-Path $dir $name)) }
function Eq($a, $b, $what) { if ("$a" -cne "$b") { throw "$what : expected '$b', got '$a'" } }
function Staged { @(Get-ChildItem -LiteralPath $global:ExportStagingRoot -Recurse -File -ErrorAction SilentlyContinue).Count }
function Names { (@(Get-ChildItem -LiteralPath $dir | Sort-Object Name | ForEach-Object Name) -join ',') }
function Test([string]$name, [scriptblock]$body) {
  if (($script:seen++ % $Of) -ne $Part) { return }
  $script:n++; $script:dir = Join-Path $work ("out [$($script:n)]"); [void][IO.Directory]::CreateDirectory($dir)
  $ui::Reset()
  if (Test-Path -LiteralPath $global:ExportStagingRoot) { Remove-Item -LiteralPath $global:ExportStagingRoot -Recurse -Force }
  try { & $body; "PASS  $name" } catch { $script:failed++; "FAIL  $name - $($_.Exception.Message)" }
}

Test 'new file lands in the requested folder' {
  $r = Export @{ view = 'v1' }
  Eq $r.ok $true ok; Eq (Read1 'v1.svg') $ui::Good content; Eq ($r.files -join ',') 'v1.svg' files; Eq $r.folder $dir folder; Eq (Names) 'v1.svg' names; Eq (Staged) 0 staged
}
Test 'existing file is replaced without a Confirm Save As prompt' {
  Old 'v1.svg'; $r = Export @{ view = 'v1' }
  Eq $ui::Prompts 0 prompts; Eq $r.ok $true ok; Eq (Read1 'v1.svg') $ui::Good content; Eq (Names) 'v1.svg' names; Eq (Staged) 0 staged
}
Test 'export that writes nothing leaves the old file alone' {
  Old 'v1.svg'; $ui::Mode = 'nothing'; $r = Export @{ view = 'v1' }
  Eq $ui::Prompts 0 prompts; Eq $r.ok $false ok; Eq (Read1 'v1.svg') '<svg>old</svg>' content; Eq (Names) 'v1.svg' names
}
Test 'half-written file never replaces the old file' {
  Old 'v1.svg'; $ui::Mode = 'partial'; $r = Export @{ view = 'v1' }
  Eq $ui::Prompts 0 prompts; Eq $r.ok $false ok; Eq (Read1 'v1.svg') '<svg>old</svg>' content; Eq (Names) 'v1.svg' names
}
Test 'waits for a file that is still being written' {
  Old 'v1.svg'; $ui::Mode = 'slow'; $r = Export @{ view = 'v1'; timeout_s = 20 }
  Eq $r.ok $true ok; Eq (Read1 'v1.svg') $ui::Good content
}
Test 'all views: replaces existing, adds new, leaves other files alone' {
  Old 'a.svg'; Old 'other.svg'; $ui::Views = 'a', 'b'; $r = Export @{}
  Eq $ui::Prompts 0 prompts; Eq $r.ok $true ok; Eq ($r.files -join ',') 'a.svg,b.svg' files
  Eq (Read1 'a.svg') $ui::Good a; Eq (Read1 'b.svg') $ui::Good b; Eq (Read1 'other.svg') '<svg>old</svg>' other
}
Test 'all views: unfinished export replaces nothing' {
  Old 'a.svg'; Old 'b.svg'; $ui::Views = 'a', 'b'; $ui::Mode = 'partial'; $r = Export @{}
  Eq $r.ok $false ok; Eq (Read1 'a.svg') '<svg>old</svg>' a; Eq (Read1 'b.svg') '<svg>old</svg>' b
}
Test 'list of views replaces each existing file' {
  Old 'a.svg'; Old 'b.svg'; $r = Export @{ views = @('a', 'b') }
  Eq $ui::Prompts 0 prompts; Eq $r.ok $true ok; Eq ($r.files -join ',') 'a.svg,b.svg' files; Eq (Read1 'a.svg') $ui::Good a; Eq (Read1 'b.svg') $ui::Good b
}
Test 'target in use: old file intact, new file kept and reported' {
  Old 'v1.svg'; $lock = [IO.File]::Open((Join-Path $dir 'v1.svg'), 'Open', 'Read', 'Read')
  try { $r = Export @{ view = 'v1' } } finally { $lock.Close() }
  Eq $r.ok $false ok; Eq (Read1 'v1.svg') '<svg>old</svg>' content; Eq (Names) 'v1.svg' names; Eq (Staged) 1 staged
  if ($r.error -notlike "*$global:ExportStagingRoot*") { throw "error does not say where the new file is: $($r.error)" }
}
Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
"$($script:n - $script:failed) of $($script:n) passed"
exit $script:failed
