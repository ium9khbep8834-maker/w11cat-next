Add-Type @"
using System; using System.Text; using System.Runtime.InteropServices; using System.Collections.Generic;
public class StartWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder sb, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L,T,R,B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  public static string Info(uint pid) {
    var sb = new StringBuilder();
    EnumWindows((h,l) => {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p == pid) {
        var cn = new StringBuilder(128); GetClassName(h, cn, 128);
        RECT r; GetWindowRect(h, out r);
        sb.AppendLine(cn + " vis=" + IsWindowVisible(h) + " rect=(" + r.L + "," + r.T + ")-(" + r.R + "," + r.B + ")");
      }
      return true;
    }, IntPtr.Zero);
    IntPtr fg = GetForegroundWindow(); uint fpid; GetWindowThreadProcessId(fg, out fpid);
    var fcn = new StringBuilder(128); GetClassName(fg, fcn, 128);
    sb.AppendLine("foreground pid=" + fpid + " class=" + fcn);
    return sb.ToString();
  }
}
"@
$ps = Get-Process StartMenuExperienceHost -ErrorAction SilentlyContinue
if (-not $ps) { "no process"; exit }
foreach ($p in $ps) { "pid=$($p.Id)"; [StartWin]::Info([uint32]$p.Id) }
