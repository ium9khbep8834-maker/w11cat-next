param(
    [Parameter(Position=0)][string]$Action,
    [Parameter(Position=1)][string]$A1,
    [Parameter(Position=2)][string]$A2
)
$ErrorActionPreference = 'Stop'
Add-Type @"
using System;
using System.Threading;
using System.Runtime.InteropServices;
public class Ui {
    [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] public struct HARDWAREINPUT { public uint uMsg; public ushort wParamL; public ushort wParamH; }
    [StructLayout(LayoutKind.Explicit)] public struct INPUT { [FieldOffset(0)] public uint type; [FieldOffset(8)] public MOUSEINPUT mi; [FieldOffset(8)] public KEYBDINPUT ki; [FieldOffset(8)] public HARDWAREINPUT hi; }
    [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint n, INPUT[] inputs, int size);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int idx);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, int data, UIntPtr extra);
    public static void Wheel(int x, int y, int delta) { SetCursorPos(x, y); Thread.Sleep(100); mouse_event(0x0800, 0, 0, delta, UIntPtr.Zero); }
    public static void Key(ushort vk) {
        INPUT[] a = new INPUT[2];
        a[0].type = 1; a[0].ki.wVk = vk;
        a[1].type = 1; a[1].ki.wVk = vk; a[1].ki.dwFlags = 2;
        SendInput(2, a, Marshal.SizeOf(typeof(INPUT)));
    }
    static INPUT Mouse(uint flags, int dx, int dy) {
        INPUT i = new INPUT(); i.type = 0; i.mi.dx = dx; i.mi.dy = dy; i.mi.dwFlags = flags; return i;
    }
    public static void Click(int x, int y, bool right) {
        int sw = GetSystemMetrics(0), sh = GetSystemMetrics(1);
        int nx = (int)(x * 65535.0 / (sw - 1)), ny = (int)(y * 65535.0 / (sh - 1));
        SetCursorPos(x, y);
        Thread.Sleep(80);
        SendInput(1, new INPUT[]{ Mouse(0x8001u, nx, ny) }, Marshal.SizeOf(typeof(INPUT)));
        Thread.Sleep(80);
        uint down = 0x8000u | (right ? 0x0008u : 0x0002u);
        uint up = 0x8000u | (right ? 0x0010u : 0x0004u);
        SendInput(1, new INPUT[]{ Mouse(down, nx, ny) }, Marshal.SizeOf(typeof(INPUT)));
        Thread.Sleep(60);
        SendInput(1, new INPUT[]{ Mouse(up, nx, ny) }, Marshal.SizeOf(typeof(INPUT)));
    }
    public static void Type(string s) {
        foreach (char c in s) {
            INPUT[] a = new INPUT[2];
            a[0].type = 1; a[0].ki.wScan = c; a[0].ki.dwFlags = 4;
            a[1].type = 1; a[1].ki.wScan = c; a[1].ki.dwFlags = 6;
            SendInput(2, a, Marshal.SizeOf(typeof(INPUT)));
            Thread.Sleep(20);
        }
    }
    public static void Combo(ushort mod, ushort vk) {
        INPUT[] a = new INPUT[4];
        a[0].type = 1; a[0].ki.wVk = mod;
        a[1].type = 1; a[1].ki.wVk = vk;
        a[2].type = 1; a[2].ki.wVk = vk; a[2].ki.dwFlags = 2;
        a[3].type = 1; a[3].ki.wVk = mod; a[3].ki.dwFlags = 2;
        SendInput(4, a, Marshal.SizeOf(typeof(INPUT)));
    }
    public static string Screen() { return GetSystemMetrics(0) + "x" + GetSystemMetrics(1); }
}
"@
switch ($Action) {
    'screen' { [Ui]::Screen() }
    'win' { [Ui]::Key(0x5B) }
    'esc' { [Ui]::Key(0x1B) }
    'key' { [Ui]::Key([Convert]::ToUInt16($A1, 16)) }
    'click' { [Ui]::Click([int]$A1, [int]$A2, $false) }
    'rclick' { [Ui]::Click([int]$A1, [int]$A2, $true) }
    'move' { [Ui]::SetCursorPos([int]$A1, [int]$A2) }
    'wheel' { [Ui]::Wheel([int]$A1, [int]$A2, -360) }
    'type' { [Ui]::Type($A1) }
    'ctrla' { [Ui]::Combo(0x11, 0x41) }
    'enter' { [Ui]::Key(0x0D) }
    'tab' { [Ui]::Key(0x09) }
}
