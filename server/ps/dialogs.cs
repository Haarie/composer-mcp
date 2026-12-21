using System; using System.Text; using System.Threading; using System.Collections.Generic; using System.Runtime.InteropServices;
// SOLIDWORKS Composer MCP 1.3.0 - dialog helpers that run on their own thread, so they keep working while a
// COM call (RunRibbonCommand, Save, ...) is blocked by a modal Composer dialog.
public static class CrDlg {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr p, EnumProc f, IntPtr l);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr h, int id);
  [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageW(IntPtr h, int m, IntPtr w, string l);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, int m, IntPtr w, IntPtr l);

  public static string Text(IntPtr h) { var s = new StringBuilder(1024); GetWindowText(h, s, 1024); return s.ToString(); }
  public static string Class(IntPtr h) { var s = new StringBuilder(256); GetClassName(h, s, 256); return s.ToString(); }
  public static List<IntPtr> Children(IntPtr p) { var r = new List<IntPtr>(); EnumChildWindows(p, (h, l) => { r.Add(h); return true; }, IntPtr.Zero); return r; }
  public static List<IntPtr> Dialogs(uint pid) {
    var r = new List<IntPtr>();
    EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p); if (p == pid && Class(h) == "#32770" && IsWindowVisible(h)) r.Add(h); return true; }, IntPtr.Zero);
    return r;
  }
  // "title | static texts | buttons(id:text)" - a readable description of a dialog
  public static string Describe(IntPtr d) {
    var texts = new List<string>(); var buttons = new List<string>();
    foreach (var c in Children(d)) {
      if (!IsWindowVisible(c)) continue;
      string cls = Class(c), t = Text(c).Trim();
      if (cls == "Static" && t.Length > 0) texts.Add(t);
      else if (cls == "Button" && t.Length > 0) buttons.Add(GetDlgCtrlID(c) + ":" + t.Replace("&", ""));
    }
    return Text(d) + " | " + string.Join(" / ", texts.ToArray()) + " | " + string.Join(", ", buttons.ToArray());
  }
  // A message box that only offers OK (no Cancel/Yes/No): safe to acknowledge automatically.
  public static bool IsOkOnly(IntPtr d) {
    IntPtr ok = GetDlgItem(d, 1);
    if (ok == IntPtr.Zero || !IsWindowVisible(ok)) return false;
    foreach (int id in new int[] { 2, 6, 7 }) { IntPtr b = GetDlgItem(d, id); if (b != IntPtr.Zero && IsWindowVisible(b)) return false; }
    foreach (var c in Children(d)) { string cls = Class(c); if (cls == "Edit" || cls == "ComboBox" || cls == "SysListView32" || cls == "DirectUIHWND") return false; }
    return true;
  }
  public static uint ProcessOf(IntPtr h) { uint p; GetWindowThreadProcessId(h, out p); return p; }
  public static void Press(IntPtr d, int id) { IntPtr b = GetDlgItem(d, id); if (b != IntPtr.Zero) PostMessage(b, 0x00F5, IntPtr.Zero, IntPtr.Zero); }
  // Button of a dialog by its caption (without "&"), case-insensitive; IntPtr.Zero if absent.
  public static IntPtr ButtonByText(IntPtr d, string caption) {
    foreach (var c in Children(d)) {
      if (Class(c) != "Button" || !IsWindowVisible(c)) continue;
      if (string.Equals(Text(c).Replace("&", "").Trim(), caption, StringComparison.OrdinalIgnoreCase)) return c;
    }
    return IntPtr.Zero;
  }
  // "The current view (...) has changed. Do you want to update it ... or save your changes in a new view?"
  // (Update / Save / Don't Save). Returns the Don't Save button when d is that question.
  public static IntPtr ViewChangedDontSave(IntPtr d) {
    bool q = false;
    foreach (var c in Children(d)) {
      if (Class(c) == "Static" && Text(c).IndexOf("The current view", StringComparison.OrdinalIgnoreCase) >= 0
          && Text(c).IndexOf("has changed", StringComparison.OrdinalIgnoreCase) >= 0) { q = true; break; }
    }
    if (!q) return IntPtr.Zero;
    IntPtr b = ButtonByText(d, "Don't Save");
    if (b == IntPtr.Zero) b = ButtonByText(d, "Don\u2019t Save");
    return b;
  }
}

// Watches a process for dialogs while a script runs. Records every dialog it sees; acknowledges
// OK-only message boxes after a delay. Never touches dialogs with Yes/No/Cancel.
// Answers "The current view has changed" (Update / Save / Don't Save) with Don't Save, so an MCP
// call never overwrites a view or adds a "View N".
public class CrDialogWatcher {
  uint pid; int autoOkMs; Thread th; volatile bool stop;
  public bool AnswerViewChanged = true;
  public List<string> Seen = new List<string>();
  Dictionary<IntPtr, DateTime> first = new Dictionary<IntPtr, DateTime>();
  public static CrDialogWatcher Start(uint pid, int autoOkMs) {
    var w = new CrDialogWatcher(); w.pid = pid; w.autoOkMs = autoOkMs;
    foreach (var d in CrDlg.Dialogs(pid)) w.first[d] = DateTime.MinValue;   // ignore dialogs that were already open
    w.th = new Thread(w.Loop); w.th.IsBackground = true; w.th.Start(); return w;
  }
  void Loop() {
    while (!stop) {
      try {
        foreach (var d in CrDlg.Dialogs(pid)) {
          if (!first.ContainsKey(d)) {
            first[d] = DateTime.Now; lock (Seen) Seen.Add(CrDlg.Describe(d));
            IntPtr ds = AnswerViewChanged ? CrDlg.ViewChangedDontSave(d) : IntPtr.Zero;
            if (ds != IntPtr.Zero) {
              Thread.Sleep(300);
              CrDlg.PostMessage(ds, 0x00F5, IntPtr.Zero, IntPtr.Zero);                // BM_CLICK
              lock (Seen) Seen.Add("  -> Don't Save pressed (view left unchanged)");
              first[d] = DateTime.MinValue;
            }
          }
          else if (first[d] != DateTime.MinValue && autoOkMs >= 0 && (DateTime.Now - first[d]).TotalMilliseconds >= autoOkMs && CrDlg.IsOkOnly(d)) {
            lock (Seen) Seen.Add("  -> OK pressed");
            CrDlg.Press(d, 1); first[d] = DateTime.MinValue;
          }
        }
      } catch { }
      Thread.Sleep(250);
    }
  }
  public string[] Stop() { stop = true; if (th != null) th.Join(1000); lock (Seen) return Seen.ToArray(); }
}

// Fills in Composer's File > Open dialog: file name, import profile, refinement slider; presses Open.
// Runs on its own thread because RunRibbonCommand(Open) does not return until the dialog is closed.
public class CrOpenHelper {
  uint pid; string path, profile; bool high; int timeoutMs; Thread th;
  public List<string> Log = new List<string>(); public volatile bool Done;
  public static CrOpenHelper Start(uint pid, string path, string profile, bool highQuality, int timeoutMs) {
    var h = new CrOpenHelper(); h.pid = pid; h.path = path; h.profile = profile; h.high = highQuality; h.timeoutMs = timeoutMs;
    h.th = new Thread(h.Run); h.th.IsBackground = true; h.th.Start(); return h;
  }
  void L(string s) { lock (Log) Log.Add(s); }
  public string[] Wait(int ms) { if (th != null) th.Join(ms); lock (Log) return Log.ToArray(); }
  void Run() {
    try {
      DateTime t0 = DateTime.Now; IntPtr dlg = IntPtr.Zero;
      while ((DateTime.Now - t0).TotalMilliseconds < 15000 && dlg == IntPtr.Zero) {
        foreach (var d in CrDlg.Dialogs(pid)) if (CrDlg.Text(d) == "Open" || CrDlg.Text(d) == "Openen") { dlg = d; break; }
        if (dlg == IntPtr.Zero) Thread.Sleep(200);
      }
      if (dlg == IntPtr.Zero) { L("Open dialog not found"); return; }
      Thread.Sleep(400);
      // import profile: the combo box that contains an item with this name
      if (!string.IsNullOrEmpty(profile)) {
        bool set = false;
        foreach (var c in CrDlg.Children(dlg)) {
          if (CrDlg.Class(c) != "ComboBox") continue;
          int idx = (int)CrDlg.SendMessageW(c, 0x0158, (IntPtr)(-1), profile);      // CB_FINDSTRINGEXACT
          if (idx < 0) continue;
          CrDlg.SendMessage(c, 0x014E, (IntPtr)idx, IntPtr.Zero);                   // CB_SETCURSEL
          int id = CrDlg.GetDlgCtrlID(c);
          CrDlg.SendMessage(CrDlg.GetParent(c), 0x0111, (IntPtr)((1 << 16) | (id & 0xFFFF)), c);  // CBN_SELCHANGE
          L("import profile: " + profile); set = true; break;
        }
        if (!set) L("import profile '" + profile + "' not found; current profile used");
        Thread.Sleep(300);
      }
      // refinement: every trackbar in the dialog to its maximum (Refinement page)
      if (high) {
        // open the "Refinement" page: second item of the tree on the left (Import, Refinement)
        foreach (var c in CrDlg.Children(dlg)) {
          if (CrDlg.Class(c) != "SysTreeView32") continue;
          IntPtr root = CrDlg.SendMessage(c, 0x110A, (IntPtr)0, IntPtr.Zero);          // TVM_GETNEXTITEM TVGN_ROOT
          IntPtr second = root == IntPtr.Zero ? IntPtr.Zero : CrDlg.SendMessage(c, 0x110A, (IntPtr)1, root);  // TVGN_NEXT
          if (second != IntPtr.Zero) { CrDlg.SendMessage(c, 0x110B, (IntPtr)9, second); Thread.Sleep(500); }   // TVM_SELECTITEM TVGN_CARET
          break;
        }
        int n = 0;
        foreach (var c in CrDlg.Children(dlg)) {
          if (CrDlg.Class(c) != "msctls_trackbar32") continue;
          int max = (int)CrDlg.SendMessage(c, 0x0402, IntPtr.Zero, IntPtr.Zero);    // TBM_GETRANGEMAX
          CrDlg.SendMessage(c, 0x0405, (IntPtr)1, (IntPtr)max);                     // TBM_SETPOS
          IntPtr par = CrDlg.GetParent(c);
          CrDlg.SendMessage(par, 0x0114, (IntPtr)((max << 16) | 4), c);             // WM_HSCROLL TB_THUMBPOSITION
          CrDlg.SendMessage(par, 0x0114, (IntPtr)8, c);                             // TB_ENDTRACK
          n++;
        }
        L(n > 0 ? "refinement at maximum (" + n + " slider)" : "no refinement slider found");
      }
      // file name
      IntPtr edit = CrDlg.GetDlgItem(dlg, 1152);
      if (edit == IntPtr.Zero) { IntPtr cb = CrDlg.GetDlgItem(dlg, 1148); if (cb != IntPtr.Zero) foreach (var c in CrDlg.Children(cb)) if (CrDlg.Class(c) == "Edit") { edit = c; break; } }
      if (edit == IntPtr.Zero) { L("file name box not found"); return; }
      CrDlg.SendMessageW(edit, 0x000C, IntPtr.Zero, path);                           // WM_SETTEXT
      Thread.Sleep(200);
      CrDlg.Press(dlg, 1);                                                          // Open
      L("Open pressed");
      // acknowledge OK-only messages during the import, record them
      var seen = new HashSet<IntPtr>(); seen.Add(dlg);
      while ((DateTime.Now - t0).TotalMilliseconds < timeoutMs) {
        bool any = false;
        foreach (var d in CrDlg.Dialogs(pid)) {
          any = true;
          if (seen.Contains(d)) continue;
          seen.Add(d); L("message: " + CrDlg.Describe(d));
          if (CrDlg.IsOkOnly(d)) { Thread.Sleep(300); CrDlg.Press(d, 1); L("  -> OK pressed"); }
        }
        if (!any && (DateTime.Now - t0).TotalMilliseconds > 3000) break;
        Thread.Sleep(300);
      }
    } catch (Exception e) { L("error: " + e.Message); }
    finally { Done = true; }
  }
}
