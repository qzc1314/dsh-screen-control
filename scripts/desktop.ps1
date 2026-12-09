[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Action,
    [string]$ArgsFile,
    [string]$OutFile
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:ServeMode = $false
$script:Stdout = $null

function Write-Result {
    param($Value)
    $json = $Value | ConvertTo-Json -Depth 8 -Compress
    if ($script:ServeMode) {
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
        $script:Stdout.WriteLine($encoded)
        $script:Stdout.Flush()
        return
    }
    if ([string]::IsNullOrEmpty($OutFile)) {
        [Console]::Out.Write($json)
    }
    else {
        [System.IO.File]::WriteAllText($OutFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    }
}

function Fail {
    param([string]$Message)
    Write-Result ([ordered]@{ ok = $false; error = $Message })
    if ($script:ServeMode) { throw 'DSH_RESPONSE_SENT' }
    exit 0
}

$script:NativeSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Diagnostics;
using System.Threading;

[StructLayout(LayoutKind.Sequential)]
public struct DsPoint { public int X; public int Y; }

[StructLayout(LayoutKind.Sequential)]
public struct DsRect { public int Left; public int Top; public int Right; public int Bottom; }

[StructLayout(LayoutKind.Sequential)]
public struct DsMonitorInfo { public int cbSize; public DsRect rcMonitor; public DsRect rcWork; public uint dwFlags; }

[StructLayout(LayoutKind.Sequential)]
public struct DsMouseInput { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

[StructLayout(LayoutKind.Sequential)]
public struct DsKeyInput { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

[StructLayout(LayoutKind.Sequential)]
public struct DsHardwareInput { public uint uMsg; public ushort wParamL; public ushort wParamH; }

[StructLayout(LayoutKind.Explicit)]
public struct DsInputUnion
{
    [FieldOffset(0)] public DsMouseInput mi;
    [FieldOffset(0)] public DsKeyInput ki;
    [FieldOffset(0)] public DsHardwareInput hi;
}

[StructLayout(LayoutKind.Sequential)]
public struct DsInput { public uint type; public DsInputUnion u; }

public class DsWindow
{
    public long hwnd;
    public string title;
    public int pid;
    public string process;
    public int x;
    public int y;
    public int width;
    public int height;
    public bool minimized;
    public bool foreground;
}

public class DsMonitor
{
    public int x;
    public int y;
    public int width;
    public int height;
    public int workX;
    public int workY;
    public int workWidth;
    public int workHeight;
    public bool primary;
}

public static class DsNative
{
    private const int SM_XVIRTUALSCREEN = 76;
    private const int SM_YVIRTUALSCREEN = 77;
    private const int SM_CXVIRTUALSCREEN = 78;
    private const int SM_CYVIRTUALSCREEN = 79;

    private const uint INPUT_MOUSE = 0;
    private const uint INPUT_KEYBOARD = 1;

    private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    private const uint MOUSEEVENTF_LEFTUP = 0x0004;
    private const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
    private const uint MOUSEEVENTF_RIGHTUP = 0x0010;
    private const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    private const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
    private const uint MOUSEEVENTF_WHEEL = 0x0800;
    private const uint MOUSEEVENTF_HWHEEL = 0x1000;

    private const uint KEYEVENTF_KEYUP = 0x0002;
    private const uint KEYEVENTF_UNICODE = 0x0004;
    private const uint KEYEVENTF_EXTENDEDKEY = 0x0001;

    private const int SW_RESTORE = 9;

    [DllImport("user32.dll")] private static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] private static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] private static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out DsPoint point);
    [DllImport("user32.dll")] private static extern uint SendInput(uint count, DsInput[] inputs, int size);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int count);
    [DllImport("user32.dll")] private static extern int GetWindowTextLength(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hwnd, out DsRect rect);
    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hwnd, int command);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint attach, uint to, bool attachState);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr param);
    [DllImport("user32.dll")] private static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, EnumMonitorProc callback, IntPtr param);
    [DllImport("user32.dll")] private static extern bool GetMonitorInfo(IntPtr monitor, ref DsMonitorInfo info);

    private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr param);
    private delegate bool EnumMonitorProc(IntPtr monitor, IntPtr hdc, IntPtr clip, IntPtr param);

    private static Dictionary<string, ushort> keys;

    private static void EnsureKeys()
    {
        if (keys != null) return;
        keys = new Dictionary<string, ushort>();
        keys["ctrl"] = 0x11; keys["control"] = 0x11;
        keys["shift"] = 0x10;
        keys["alt"] = 0x12; keys["menu"] = 0x12;
        keys["win"] = 0x5B; keys["cmd"] = 0x5B; keys["meta"] = 0x5B; keys["super"] = 0x5B;
        keys["enter"] = 0x0D; keys["return"] = 0x0D;
        keys["tab"] = 0x09;
        keys["esc"] = 0x1B; keys["escape"] = 0x1B;
        keys["space"] = 0x20;
        keys["backspace"] = 0x08; keys["back"] = 0x08;
        keys["delete"] = 0x2E; keys["del"] = 0x2E;
        keys["insert"] = 0x2D; keys["ins"] = 0x2D;
        keys["home"] = 0x24; keys["end"] = 0x23;
        keys["pageup"] = 0x21; keys["pgup"] = 0x21;
        keys["pagedown"] = 0x22; keys["pgdn"] = 0x22;
        keys["up"] = 0x26; keys["down"] = 0x28; keys["left"] = 0x25; keys["right"] = 0x27;
        keys["arrowup"] = 0x26; keys["arrowdown"] = 0x28; keys["arrowleft"] = 0x25; keys["arrowright"] = 0x27;
        keys["capslock"] = 0x14;
        keys["numlock"] = 0x90;
        keys["scrolllock"] = 0x91;
        keys["printscreen"] = 0x2C; keys["prtsc"] = 0x2C;
        keys["pause"] = 0x13;
        keys["apps"] = 0x5D;
        keys["`"] = 0xC0; keys["-"] = 0xBD; keys["="] = 0xBB;
        keys["["] = 0xDB; keys["]"] = 0xDD; keys["\\"] = 0xDC;
        keys[";"] = 0xBA; keys["'"] = 0xDE; keys[","] = 0xBC; keys["."] = 0xBE; keys["/"] = 0xBF;
        for (int i = 0; i < 10; i++) keys[i.ToString()] = (ushort)(0x30 + i);
        for (int i = 1; i <= 24; i++) keys["f" + i.ToString()] = (ushort)(0x6F + i);
        for (int i = 0; i < 10; i++) keys["num" + i.ToString()] = (ushort)(0x60 + i);
        keys["num*"] = 0x6A; keys["num+"] = 0x6B; keys["num-"] = 0x6D; keys["num."] = 0x6E; keys["num/"] = 0x6F;
    }

    private static bool IsExtended(ushort vk)
    {
        return vk == 0x26 || vk == 0x28 || vk == 0x25 || vk == 0x27
            || vk == 0x2D || vk == 0x2E || vk == 0x24 || vk == 0x23
            || vk == 0x21 || vk == 0x22 || vk == 0x90 || vk == 0x2C
            || vk == 0x6F || vk == 0x5D || vk == 0x5C;
    }

    public static string EnableDpiAwareness()
    {
        try
        {
            if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return "per-monitor-v2";
        }
        catch (Exception) { }
        try
        {
            if (SetProcessDPIAware()) return "system";
        }
        catch (Exception) { }
        return "none";
    }

    public static DsRect GetVirtualScreen()
    {
        DsRect rect = new DsRect();
        rect.Left = GetSystemMetrics(SM_XVIRTUALSCREEN);
        rect.Top = GetSystemMetrics(SM_YVIRTUALSCREEN);
        rect.Right = rect.Left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
        rect.Bottom = rect.Top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
        return rect;
    }

    public static DsPoint GetCursor()
    {
        DsPoint point;
        GetCursorPos(out point);
        return point;
    }

    public static void MoveTo(int x, int y)
    {
        SetCursorPos(x, y);
    }

    public static void MoveSmooth(int x, int y, int durationMs)
    {
        DsPoint start = GetCursor();
        if (durationMs <= 0)
        {
            SetCursorPos(x, y);
            return;
        }
        int steps = durationMs / 10;
        if (steps < 4) steps = 4;
        if (steps > 120) steps = 120;
        int sleep = durationMs / steps;
        for (int i = 1; i <= steps; i++)
        {
            double t = (double)i / (double)steps;
            double eased = t * t * (3.0 - 2.0 * t);
            int cx = (int)Math.Round(start.X + (x - start.X) * eased);
            int cy = (int)Math.Round(start.Y + (y - start.Y) * eased);
            SetCursorPos(cx, cy);
            Thread.Sleep(sleep);
        }
    }

    public static void Button(int which, bool down)
    {
        uint flag;
        if (which == 2) flag = down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
        else if (which == 3) flag = down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
        else flag = down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
        DsInput input = new DsInput();
        input.type = INPUT_MOUSE;
        input.u.mi.dx = 0;
        input.u.mi.dy = 0;
        input.u.mi.mouseData = 0;
        input.u.mi.dwFlags = flag;
        input.u.mi.time = 0;
        input.u.mi.dwExtraInfo = IntPtr.Zero;
        DsInput[] batch = new DsInput[] { input };
        SendInput(1, batch, Marshal.SizeOf(typeof(DsInput)));
    }

    public static void Wheel(int notches, bool horizontal)
    {
        DsInput input = new DsInput();
        input.type = INPUT_MOUSE;
        input.u.mi.dx = 0;
        input.u.mi.dy = 0;
        input.u.mi.mouseData = unchecked((uint)(notches * 120));
        input.u.mi.dwFlags = horizontal ? MOUSEEVENTF_HWHEEL : MOUSEEVENTF_WHEEL;
        input.u.mi.time = 0;
        input.u.mi.dwExtraInfo = IntPtr.Zero;
        DsInput[] batch = new DsInput[] { input };
        SendInput(1, batch, Marshal.SizeOf(typeof(DsInput)));
    }

    public static bool SendUnicodeChar(char ch)
    {
        DsInput[] batch = new DsInput[2];
        batch[0].type = INPUT_KEYBOARD;
        batch[0].u.ki.wVk = 0;
        batch[0].u.ki.wScan = ch;
        batch[0].u.ki.dwFlags = KEYEVENTF_UNICODE;
        batch[1].type = INPUT_KEYBOARD;
        batch[1].u.ki.wVk = 0;
        batch[1].u.ki.wScan = ch;
        batch[1].u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
        return SendInput(2, batch, Marshal.SizeOf(typeof(DsInput))) == 2;
    }

    public static void KeyTap(ushort vk)
    {
        bool extended = IsExtended(vk);
        DsInput[] batch = new DsInput[2];
        batch[0].type = INPUT_KEYBOARD;
        batch[0].u.ki.wVk = vk;
        batch[0].u.ki.wScan = 0;
        batch[0].u.ki.dwFlags = extended ? KEYEVENTF_EXTENDEDKEY : 0;
        batch[1].type = INPUT_KEYBOARD;
        batch[1].u.ki.wVk = vk;
        batch[1].u.ki.wScan = 0;
        batch[1].u.ki.dwFlags = (extended ? KEYEVENTF_EXTENDEDKEY : 0) | KEYEVENTF_KEYUP;
        SendInput(2, batch, Marshal.SizeOf(typeof(DsInput)));
    }

    public static ushort ResolveKey(string name)
    {
        EnsureKeys();
        string key = name.Trim().ToLowerInvariant();
        if (keys.ContainsKey(key)) return keys[key];
        if (key.Length == 1)
        {
            char ch = key[0];
            if (ch >= 'a' && ch <= 'z') return (ushort)(0x41 + (ch - 'a'));
            if (ch >= '0' && ch <= '9') return (ushort)(0x30 + (ch - '0'));
        }
        return 0;
    }

    public static string PressCombo(string spec)
    {
        EnsureKeys();
        string[] raw = spec.Split('+');
        List<ushort> codes = new List<ushort>();
        foreach (string part in raw)
        {
            if (part.Trim().Length == 0) continue;
            ushort vk = ResolveKey(part);
            if (vk == 0) return "unknown key: " + part.Trim();
            codes.Add(vk);
        }
        if (codes.Count == 0) return "empty key spec";
        for (int i = 0; i < codes.Count - 1; i++)
        {
            bool extended = IsExtended(codes[i]);
            DsInput input = new DsInput();
            input.type = INPUT_KEYBOARD;
            input.u.ki.wVk = codes[i];
            input.u.ki.wScan = 0;
            input.u.ki.dwFlags = extended ? KEYEVENTF_EXTENDEDKEY : 0;
            DsInput[] batch = new DsInput[] { input };
            SendInput(1, batch, Marshal.SizeOf(typeof(DsInput)));
        }
        KeyTap(codes[codes.Count - 1]);
        for (int i = codes.Count - 2; i >= 0; i--)
        {
            bool extended = IsExtended(codes[i]);
            DsInput input = new DsInput();
            input.type = INPUT_KEYBOARD;
            input.u.ki.wVk = codes[i];
            input.u.ki.wScan = 0;
            input.u.ki.dwFlags = (extended ? KEYEVENTF_EXTENDEDKEY : 0) | KEYEVENTF_KEYUP;
            DsInput[] batch = new DsInput[] { input };
            SendInput(1, batch, Marshal.SizeOf(typeof(DsInput)));
        }
        return null;
    }

    public static DsWindow[] ListWindows()
    {
        List<DsWindow> found = new List<DsWindow>();
        IntPtr foreground = GetForegroundWindow();
        EnumWindows(delegate(IntPtr hwnd, IntPtr param)
        {
            if (!IsWindowVisible(hwnd)) return true;
            int length = GetWindowTextLength(hwnd);
            if (length <= 0) return true;
            StringBuilder buffer = new StringBuilder(length + 1);
            GetWindowText(hwnd, buffer, buffer.Capacity);
            string title = buffer.ToString();
            if (title.Length == 0) return true;
            DsRect rect;
            if (!GetWindowRect(hwnd, out rect)) return true;
            int pidRaw;
            uint pidValue;
            GetWindowThreadProcessId(hwnd, out pidValue);
            pidRaw = unchecked((int)pidValue);
            string processName = "";
            try { processName = Process.GetProcessById(pidRaw).ProcessName; }
            catch (Exception) { }
            DsWindow item = new DsWindow();
            item.hwnd = hwnd.ToInt64();
            item.title = title;
            item.pid = pidRaw;
            item.process = processName;
            item.x = rect.Left;
            item.y = rect.Top;
            item.width = rect.Right - rect.Left;
            item.height = rect.Bottom - rect.Top;
            item.minimized = IsIconic(hwnd);
            item.foreground = (hwnd == foreground);
            found.Add(item);
            return true;
        }, IntPtr.Zero);
        return found.ToArray();
    }

    public static DsWindow DescribeForeground()
    {
        DsWindow item = new DsWindow();
        IntPtr hwnd = GetForegroundWindow();
        item.hwnd = hwnd.ToInt64();
        int length = GetWindowTextLength(hwnd);
        StringBuilder buffer = new StringBuilder(length + 2);
        GetWindowText(hwnd, buffer, buffer.Capacity);
        item.title = buffer.ToString();
        uint pidValue;
        GetWindowThreadProcessId(hwnd, out pidValue);
        item.pid = unchecked((int)pidValue);
        try { item.process = Process.GetProcessById(item.pid).ProcessName; }
        catch (Exception) { item.process = ""; }
        DsRect rect;
        if (GetWindowRect(hwnd, out rect))
        {
            item.x = rect.Left;
            item.y = rect.Top;
            item.width = rect.Right - rect.Left;
            item.height = rect.Bottom - rect.Top;
        }
        item.minimized = IsIconic(hwnd);
        item.foreground = true;
        return item;
    }

    public static bool Activate(long handle)
    {
        IntPtr hwnd = new IntPtr(handle);
        if (!IsWindow(hwnd)) return false;
        if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
        IntPtr foreground = GetForegroundWindow();
        if (foreground == hwnd) return true;
        uint foregroundThread;
        GetWindowThreadProcessId(foreground, out foregroundThread);
        uint currentThread = GetCurrentThreadId();
        bool attached = false;
        if (foregroundThread != 0 && foregroundThread != currentThread)
        {
            attached = AttachThreadInput(currentThread, foregroundThread, true);
        }
        bool ok = SetForegroundWindow(hwnd);
        if (!ok) ok = BringWindowToTop(hwnd);
        if (attached) AttachThreadInput(currentThread, foregroundThread, false);
        Thread.Sleep(60);
        return GetForegroundWindow() == hwnd;
    }

    public static DsWindow FindWindowByTitle(string needle)
    {
        if (string.IsNullOrEmpty(needle)) return null;
        string lower = needle.ToLowerInvariant();
        DsWindow best = null;
        DsWindow[] all = ListWindows();
        foreach (DsWindow item in all)
        {
            string title = (item.title ?? "").ToLowerInvariant();
            if (title.Length == 0) continue;
            if (title.Contains(lower))
            {
                if (best == null) best = item;
                else if (best.minimized && !item.minimized) best = item;
            }
        }
        return best;
    }

    public static DsMonitor[] ListMonitors()
    {
        List<DsMonitor> monitors = new List<DsMonitor>();
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, delegate(IntPtr monitor, IntPtr hdc, IntPtr clip, IntPtr param)
        {
            DsMonitorInfo info = new DsMonitorInfo();
            info.cbSize = Marshal.SizeOf(typeof(DsMonitorInfo));
            if (GetMonitorInfo(monitor, ref info))
            {
                DsMonitor entry = new DsMonitor();
                entry.x = info.rcMonitor.Left;
                entry.y = info.rcMonitor.Top;
                entry.width = info.rcMonitor.Right - info.rcMonitor.Left;
                entry.height = info.rcMonitor.Bottom - info.rcMonitor.Top;
                entry.workX = info.rcWork.Left;
                entry.workY = info.rcWork.Top;
                entry.workWidth = info.rcWork.Right - info.rcWork.Left;
                entry.workHeight = info.rcWork.Bottom - info.rcWork.Top;
                entry.primary = (info.dwFlags & 1) == 1;
                monitors.Add(entry);
            }
            return true;
        }, IntPtr.Zero);
        return monitors.ToArray();
    }
}
'@

function Initialize-Native {
    if ('DsNative' -as [type]) { return }
    $cacheDir = Join-Path $env:LOCALAPPDATA 'dsh-screen-control\bin'
    $dll = Join-Path $cacheDir 'DesktopNative.dll'
    if ((Test-Path -LiteralPath $dll)) {
        try {
            [void][System.Reflection.Assembly]::LoadFrom($dll)
            if ('DsNative' -as [type]) { return }
        }
        catch { }
        try { Remove-Item -LiteralPath $dll -Force -ErrorAction SilentlyContinue } catch { }
    }
    try {
        if (-not (Test-Path -LiteralPath $cacheDir)) { [void][System.IO.Directory]::CreateDirectory($cacheDir) }
        Add-Type -TypeDefinition $script:NativeSource -Language CSharp -OutputAssembly $dll -ErrorAction Stop
    }
    catch { }
    if ((Test-Path -LiteralPath $dll)) {
        try { [void][System.Reflection.Assembly]::LoadFrom($dll) } catch { }
    }
    if (-not ('DsNative' -as [type])) {
        Add-Type -TypeDefinition $script:NativeSource -Language CSharp -ErrorAction Stop
    }
}

function Get-Arg {
    param([string]$Name, $Default = $null)
    if ($script:A.ContainsKey($Name) -and $null -ne $script:A[$Name]) { return $script:A[$Name] }
    return $Default
}

function Ensure-Drawing {
    if (-not ('System.Drawing.Bitmap' -as [type])) {
        Add-Type -AssemblyName System.Drawing
    }
}

function Save-Jpeg {
    param($Bitmap, [string]$Path, [int]$Quality)
    $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
    $parameters = New-Object System.Drawing.Imaging.EncoderParameters(1)
    $parameters.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [int64]$Quality)
    $Bitmap.Save($Path, $codec, $parameters)
}

function Copy-ImageCopy {
    param($Bitmap, [double]$Factor)
    $width = [int][Math]::Max(1, [Math]::Round($Bitmap.Width * $Factor))
    $height = [int][Math]::Max(1, [Math]::Round($Bitmap.Height * $Factor))
    $target = New-Object System.Drawing.Bitmap($width, $height, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [System.Drawing.Graphics]::FromImage($target)
    $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::Bilinear
    $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    $graphics.DrawImage($Bitmap, 0, 0, $width, $height)
    $graphics.Dispose()
    return $target
}

function Invoke-Capture {
    Ensure-Drawing
    [void][DsNative]::EnableDpiAwareness()
    $path = [string](Get-Arg 'path' '')
    if ([string]::IsNullOrEmpty($path)) { Fail 'capture requires args.path' }

    $virtual = [DsNative]::GetVirtualScreen()
    $rx = $virtual.Left
    $ry = $virtual.Top
    $rw = $virtual.Right - $virtual.Left
    $rh = $virtual.Bottom - $virtual.Top

    $region = Get-Arg 'region' $null
    if ($null -ne $region) {
        if ($null -ne $region.x) { $rx = [int]$region.x }
        if ($null -ne $region.y) { $ry = [int]$region.y }
        if ($null -ne $region.width) { $rw = [int]$region.width }
        if ($null -ne $region.height) { $rh = [int]$region.height }
    }
    if ($rw -le 0 -or $rh -le 0) { Fail ("invalid capture region $rx,$ry ${rw}x${rh}") }

    $bitmap = New-Object System.Drawing.Bitmap($rw, $rh, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $graphics.CopyFromScreen($rx, $ry, 0, 0, (New-Object System.Drawing.Size($rw, $rh)), [System.Drawing.CopyPixelOperation]::SourceCopy)

    $gridStep = [int](Get-Arg 'grid' 0)
    if ($gridStep -gt 0) {
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(150, 255, 0, 0), 1)
        $font = New-Object System.Drawing.Font('Consolas', 13, [System.Drawing.FontStyle]::Bold)
        $brushBack = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(170, 0, 0, 0))
        $brushText = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 255, 255, 0))
        $x = 0
        while ($x -lt $rw) {
            $graphics.DrawLine($pen, $x, 0, $x, $rh)
            $label = [string]($rx + $x)
            $graphics.FillRectangle($brushBack, $x + 1, 1, 52, 20)
            $graphics.DrawString($label, $font, $brushText, ($x + 2), 2)
            $x += $gridStep
        }
        $y = 0
        while ($y -lt $rh) {
            $graphics.DrawLine($pen, 0, $y, $rw, $y)
            $label = [string]($ry + $y)
            $graphics.FillRectangle($brushBack, 1, $y + 1, 52, 20)
            $graphics.DrawString($label, $font, $brushText, 2, ($y + 2))
            $y += $gridStep
        }
        $pen.Dispose(); $font.Dispose(); $brushBack.Dispose(); $brushText.Dispose()
    }
    $graphics.Dispose()

    $maxWidth = [int](Get-Arg 'max_width' 1600)
    $maxBytes = [int](Get-Arg 'max_bytes' 4000000)
    $maxPixels = [int](Get-Arg 'max_pixels' 20000000)
    $format = [string](Get-Arg 'format' 'auto')

    $factor = 1.0
    if ($maxWidth -gt 0 -and $bitmap.Width -gt $maxWidth) { $factor = [double]$maxWidth / [double]$bitmap.Width }
    if ($maxPixels -gt 0) {
        $pixels = [double]$bitmap.Width * [double]$bitmap.Height
        if ($pixels -gt $maxPixels) {
            $pixelFactor = [Math]::Sqrt([double]$maxPixels / $pixels)
            if ($pixelFactor -lt $factor) { $factor = $pixelFactor }
        }
    }
    if ($factor -lt 1.0) {
        $scaled = Copy-ImageCopy $bitmap $factor
        $bitmap.Dispose()
        $bitmap = $scaled
    }

    # JPEG encodes ~6x faster than PNG on UI screenshots and is ~4x smaller;
    # PNG still wins on small crops, where it is both fast and lossless.
    if ($format -eq 'png') { $useJpeg = $false }
    elseif ($format -eq 'jpeg' -or $format -eq 'jpg') { $useJpeg = $true }
    else { $useJpeg = ($bitmap.Width * $bitmap.Height) -ge 307200 }

    $jpegPath = [System.IO.Path]::ChangeExtension($path, '.jpg')
    if ($useJpeg) {
        $quality = 88
        do {
            Save-Jpeg $bitmap $jpegPath $quality
            $jpegBytes = (Get-Item -LiteralPath $jpegPath).Length
            $quality -= 12
        } while ($jpegBytes -gt $maxBytes -and $quality -ge 45)
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        $path = $jpegPath
        $bytes = $jpegBytes
        $mediaType = 'image/jpeg'
    }
    else {
        $bitmap.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
        $bytes = (Get-Item -LiteralPath $path).Length
        $mediaType = 'image/png'
        if ($bytes -gt $maxBytes) {
            $quality = 88
            do {
                Save-Jpeg $bitmap $jpegPath $quality
                $jpegBytes = (Get-Item -LiteralPath $jpegPath).Length
                $quality -= 12
            } while ($jpegBytes -gt $maxBytes -and $quality -ge 45)
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            $path = $jpegPath
            $bytes = $jpegBytes
            $mediaType = 'image/jpeg'
        }
    }

    $width = $bitmap.Width
    $height = $bitmap.Height
    $bitmap.Dispose()

    $cursor = [DsNative]::GetCursor()
    $foreground = [DsNative]::DescribeForeground()

    Write-Result ([ordered]@{
            ok         = $true
            path       = $path
            mediaType  = $mediaType
            bytes      = $bytes
            width      = $width
            height     = $height
            region     = [ordered]@{ x = $rx; y = $ry; width = $rw; height = $rh }
            scale      = [Math]::Round(([double]$width / [double]$rw), 6)
            grid       = $gridStep
            cursor     = [ordered]@{ x = $cursor.X; y = $cursor.Y }
            foreground = $foreground
        })
}

function Invoke-Probe {
    [void][DsNative]::EnableDpiAwareness()
    $virtual = [DsNative]::GetVirtualScreen()
    $cursor = [DsNative]::GetCursor()
    $foreground = [DsNative]::DescribeForeground()
    $monitors = [DsNative]::ListMonitors()
    $windows = [DsNative]::ListWindows()
    Write-Result ([ordered]@{
            ok           = $true
            dpi          = [DsNative]::EnableDpiAwareness()
            virtualScreen = [ordered]@{ x = $virtual.Left; y = $virtual.Top; width = $virtual.Right - $virtual.Left; height = $virtual.Bottom - $virtual.Top }
            cursor       = [ordered]@{ x = $cursor.X; y = $cursor.Y }
            foreground   = $foreground
            monitors     = $monitors
            windowCount  = $windows.Count
            powershell   = $PSVersionTable.PSVersion.ToString()
            os           = [System.Environment]::OSVersion.VersionString
        })
}

function Invoke-Move {
    $x = [int](Get-Arg 'x' 0)
    $y = [int](Get-Arg 'y' 0)
    $duration = [int](Get-Arg 'duration_ms' 0)
    [void][DsNative]::EnableDpiAwareness()
    [DsNative]::MoveSmooth($x, $y, $duration)
    $cursor = [DsNative]::GetCursor()
    Write-Result ([ordered]@{ ok = $true; cursor = [ordered]@{ x = $cursor.X; y = $cursor.Y } })
}

function Invoke-Click {
    $hasX = $script:A.ContainsKey('x') -and $null -ne $script:A['x']
    $buttonName = [string](Get-Arg 'button' 'left')
    $which = 1
    if ($buttonName -eq 'right') { $which = 2 }
    elseif ($buttonName -eq 'middle') { $which = 3 }
    $clicks = [int](Get-Arg 'clicks' 1)
    if ($clicks -lt 1) { $clicks = 1 }
    $interval = [int](Get-Arg 'interval_ms' 120)
    [void][DsNative]::EnableDpiAwareness()
    if ($hasX) {
        [DsNative]::MoveSmooth([int](Get-Arg 'x' 0), [int](Get-Arg 'y' 0), [int](Get-Arg 'duration_ms' 0))
    }
    for ($i = 0; $i -lt $clicks; $i++) {
        [DsNative]::Button($which, $true)
        Start-Sleep -Milliseconds 30
        [DsNative]::Button($which, $false)
        if ($i -lt ($clicks - 1)) { Start-Sleep -Milliseconds $interval }
    }
    $cursor = [DsNative]::GetCursor()
    Write-Result ([ordered]@{
            ok     = $true
            button = $buttonName
            clicks = $clicks
            cursor = [ordered]@{ x = $cursor.X; y = $cursor.Y }
            foreground = [DsNative]::DescribeForeground()
        })
}

function Invoke-Drag {
    $from = Get-Arg 'from' $null
    $to = Get-Arg 'to' $null
    if ($null -eq $from -or $null -eq $to) { Fail 'drag requires args.from and args.to' }
    $buttonName = [string](Get-Arg 'button' 'left')
    $which = 1
    if ($buttonName -eq 'right') { $which = 2 }
    elseif ($buttonName -eq 'middle') { $which = 3 }
    $duration = [int](Get-Arg 'duration_ms' 400)
    [void][DsNative]::EnableDpiAwareness()
    [DsNative]::MoveSmooth([int]$from.x, [int]$from.y, 0)
    Start-Sleep -Milliseconds 60
    [DsNative]::Button($which, $true)
    Start-Sleep -Milliseconds 60
    [DsNative]::MoveSmooth([int]$to.x, [int]$to.y, $duration)
    Start-Sleep -Milliseconds 80
    [DsNative]::Button($which, $false)
    $cursor = [DsNative]::GetCursor()
    Write-Result ([ordered]@{ ok = $true; cursor = [ordered]@{ x = $cursor.X; y = $cursor.Y } })
}

function Invoke-Scroll {
    $hasX = $script:A.ContainsKey('x') -and $null -ne $script:A['x']
    $delta = [int](Get-Arg 'delta' -3)
    $horizontal = [bool](Get-Arg 'horizontal' $false)
    [void][DsNative]::EnableDpiAwareness()
    if ($hasX) { [DsNative]::MoveSmooth([int](Get-Arg 'x' 0), [int](Get-Arg 'y' 0), 0) }
    [DsNative]::Wheel($delta, $horizontal)
    Write-Result ([ordered]@{ ok = $true; delta = $delta; horizontal = $horizontal })
}

function Invoke-Type {
    $text = [string](Get-Arg 'text' '')
    $method = [string](Get-Arg 'method' 'type')
    $interval = [int](Get-Arg 'interval_ms' 0)
    [void][DsNative]::EnableDpiAwareness()
    if ($method -eq 'paste') {
        Set-Clipboard -Value $text
        Start-Sleep -Milliseconds 80
        [void][DsNative]::PressCombo('ctrl+v')
        Write-Result ([ordered]@{ ok = $true; method = 'paste'; length = $text.Length })
        return
    }
    $sent = 0
    $normalized = $text -replace "`r`n", "`n"
    foreach ($ch in $normalized.ToCharArray()) {
        if ($ch -eq "`n") {
            [DsNative]::KeyTap([uint16]0x0D)
        }
        else {
            [void][DsNative]::SendUnicodeChar($ch)
        }
        $sent++
        if ($interval -gt 0) { Start-Sleep -Milliseconds $interval }
        elseif (($sent % 40) -eq 0) { Start-Sleep -Milliseconds 15 }
    }
    Write-Result ([ordered]@{ ok = $true; method = 'type'; length = $text.Length })
}

function Invoke-Keys {
    $spec = [string](Get-Arg 'keys' '')
    $repeat = [int](Get-Arg 'repeat' 1)
    if ([string]::IsNullOrEmpty($spec)) { Fail 'keys requires args.keys' }
    if ($repeat -lt 1) { $repeat = 1 }
    [void][DsNative]::EnableDpiAwareness()
    $lastError = $null
    for ($i = 0; $i -lt $repeat; $i++) {
        $lastError = [DsNative]::PressCombo($spec)
        if ($lastError) { Fail $lastError }
        if ($i -lt ($repeat - 1)) { Start-Sleep -Milliseconds 60 }
    }
    Write-Result ([ordered]@{ ok = $true; keys = $spec; repeat = $repeat })
}

function Invoke-Windows {
    $filter = [string](Get-Arg 'filter' '')
    $windows = [DsNative]::ListWindows()
    if (-not [string]::IsNullOrEmpty($filter)) {
        $low = $filter.ToLowerInvariant()
        $windows = $windows | Where-Object { ($_.title -and $_.title.ToLowerInvariant().Contains($low)) -or ($_.process -and $_.process.ToLowerInvariant().Contains($low)) }
    }
    Write-Result ([ordered]@{ ok = $true; count = @($windows).Count; windows = @($windows) })
}

function Invoke-Activate {
    $handle = Get-Arg 'hwnd' $null
    $title = [string](Get-Arg 'title' '')
    [void][DsNative]::EnableDpiAwareness()
    if ($null -eq $handle) {
        if ([string]::IsNullOrEmpty($title)) { Fail 'activate requires hwnd or title' }
        $match = [DsNative]::FindWindowByTitle($title)
        if ($null -eq $match) { Fail ("no window matching '" + $title + "'") }
        $handle = $match.hwnd
    }
    $ok = [DsNative]::Activate([long]$handle)
    Start-Sleep -Milliseconds 120
    Write-Result ([ordered]@{ ok = $ok; foreground = [DsNative]::DescribeForeground() })
}

function Invoke-Clipboard {
    $mode = [string](Get-Arg 'mode' 'read')
    if ($mode -eq 'write') {
        $text = [string](Get-Arg 'text' '')
        Set-Clipboard -Value $text
        Write-Result ([ordered]@{ ok = $true; length = $text.Length })
        return
    }
    $value = Get-Clipboard -Raw -ErrorAction SilentlyContinue
    Write-Result ([ordered]@{ ok = $true; text = [string]$value })
}

function Dispatch {
    param([string]$Name)
    switch ($Name) {
        'probe' { Invoke-Probe }
        'capture' { Invoke-Capture }
        'move' { Invoke-Move }
        'click' { Invoke-Click }
        'drag' { Invoke-Drag }
        'scroll' { Invoke-Scroll }
        'type' { Invoke-Type }
        'keys' { Invoke-Keys }
        'windows' { Invoke-Windows }
        'activate' { Invoke-Activate }
        'clipboard' { Invoke-Clipboard }
        default { Fail ("unknown action: " + $Name) }
    }
}

function Invoke-Serve {
    $script:ServeMode = $true
    $script:Stdout = [Console]::Out
    $stdin = [Console]::In
    $script:Stdout.WriteLine('READY')
    $script:Stdout.Flush()
    while ($true) {
        $line = $stdin.ReadLine()
        if ($null -eq $line) { break }
        $trimmed = $line.Trim()
        if ($trimmed.Length -eq 0) { continue }
        $script:A = @{}
        try {
            $json = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($trimmed))
            $request = $json | ConvertFrom-Json
            if ($null -ne $request.args) {
                foreach ($property in $request.args.PSObject.Properties) { $script:A[$property.Name] = $property.Value }
            }
            Dispatch ([string]$request.action)
        }
        catch {
            if ($_.Exception.Message -ne 'DSH_RESPONSE_SENT') {
                try { Fail ($_.Exception.Message) } catch { }
            }
        }
    }
}

try {
    Initialize-Native
    if ($Action -eq 'serve') {
        Invoke-Serve
    }
    else {
        $script:A = @{}
        if (-not [string]::IsNullOrEmpty($ArgsFile) -and (Test-Path -LiteralPath $ArgsFile)) {
            $raw = [System.IO.File]::ReadAllText($ArgsFile, [System.Text.Encoding]::UTF8)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = $raw | ConvertFrom-Json
                foreach ($property in $parsed.PSObject.Properties) { $script:A[$property.Name] = $property.Value }
            }
        }
        Dispatch $Action
    }
}
catch {
    if ($_.Exception.Message -ne 'DSH_RESPONSE_SENT') {
        try { Fail ($_.Exception.Message) } catch { }
    }
}
