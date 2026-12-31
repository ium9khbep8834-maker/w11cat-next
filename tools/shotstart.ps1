param(
    [string]$Path = "startmenu.png",
    [int]$Pad = 8
)
# 只截取开始菜单窗口区域（避免把桌面/其它窗口内容截进截图）
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class WinCap {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    public static IntPtr FindStartMenu(uint targetPid) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h)) return true;
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (pid != targetPid) return true;
            RECT r; GetWindowRect(h, out r);
            if ((r.Right - r.Left) > 400 && (r.Bottom - r.Top) > 300) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
"@
$p = Get-Process StartMenuExperienceHost -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { throw 'StartMenuExperienceHost 未运行，请先按 Win 打开开始菜单' }
$h = [WinCap]::FindStartMenu([uint32]$p.Id)
if ($h -eq [IntPtr]::Zero) { throw '未找到开始菜单窗口，请确认开始菜单已打开' }
$r = New-Object WinCap+RECT
[void][WinCap]::GetWindowRect($h, [ref]$r)
$x = [Math]::Max(0, $r.Left - $Pad); $y = [Math]::Max(0, $r.Top - $Pad)
$w = ($r.Right - $r.Left) + $Pad * 2; $hh = ($r.Bottom - $r.Top) + $Pad * 2
$bmp = New-Object System.Drawing.Bitmap $w, $hh
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($x, $y, 0, 0, (New-Object System.Drawing.Size $w, $hh))
$bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
Write-Output ("CAPTURED {0} {1}x{2} rect=({3},{4})-({5},{6})" -f $Path, $w, $hh, $r.Left, $r.Top, $r.Right, $r.Bottom)
