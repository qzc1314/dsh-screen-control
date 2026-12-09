// dsh-screen-control host.
//
// A single-file, dependency-free Windows desktop driver for DeepSeek Harness:
// screen capture, real mouse input, Unicode keyboard input, window control and
// the clipboard, spoken over a line-oriented base64 JSON protocol on stdio.
//
// Build: scripts/build.ps1 (uses the csc.exe shipped with .NET Framework).
// Wire protocol: one request per line on stdin, one response per line on stdout.
//   request  = base64(utf8({"action":"capture","args":{...}}))
//   response = base64(utf8({"ok":true,...}))
// The process prints "READY" once, after the window/DPI layer is initialised.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace DshScreenControl
{
    internal static class Native
    {
        public const int SM_XVIRTUALSCREEN = 76;
        public const int SM_YVIRTUALSCREEN = 77;
        public const int SM_CXVIRTUALSCREEN = 78;
        public const int SM_CYVIRTUALSCREEN = 79;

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
        [DllImport("user32.dll")] private static extern bool GetCursorPos(out Point32 point);
        [DllImport("user32.dll")] private static extern uint SendInput(uint count, Input[] inputs, int size);
        [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int count);
        [DllImport("user32.dll")] private static extern int GetWindowTextLength(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hwnd, out Rect32 rect);
        [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hwnd, int command);
        [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern bool BringWindowToTop(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
        [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
        [DllImport("user32.dll")] private static extern bool AttachThreadInput(uint attach, uint attachTo, bool state);
        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr param);
        [DllImport("user32.dll")] private static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, EnumMonitorProc callback, IntPtr param);
        [DllImport("user32.dll")] private static extern bool GetMonitorInfo(IntPtr monitor, ref MonitorInfo info);

        private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr param);
        private delegate bool EnumMonitorProc(IntPtr monitor, IntPtr hdc, IntPtr clip, IntPtr param);

        [StructLayout(LayoutKind.Sequential)]
        public struct Point32 { public int X; public int Y; }

        [StructLayout(LayoutKind.Sequential)]
        public struct Rect32 { public int Left; public int Top; public int Right; public int Bottom; }

        [StructLayout(LayoutKind.Sequential)]
        public struct MonitorInfo
        {
            public int cbSize;
            public Rect32 rcMonitor;
            public Rect32 rcWork;
            public uint dwFlags;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MouseInput
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct KeyInput
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct HardwareInput
        {
            public uint uMsg;
            public ushort wParamL;
            public ushort wParamH;
        }

        [StructLayout(LayoutKind.Explicit)]
        private struct InputUnion
        {
            [FieldOffset(0)] public MouseInput mi;
            [FieldOffset(0)] public KeyInput ki;
            [FieldOffset(0)] public HardwareInput hi;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct Input
        {
            public uint type;
            public InputUnion u;
        }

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
            keys["capslock"] = 0x14; keys["numlock"] = 0x90; keys["scrolllock"] = 0x91;
            keys["printscreen"] = 0x2C; keys["prtsc"] = 0x2C;
            keys["pause"] = 0x13; keys["apps"] = 0x5D;
            keys["`"] = 0xC0; keys["-"] = 0xBD; keys["="] = 0xBB;
            keys["["] = 0xDB; keys["]"] = 0xDD; keys["\\"] = 0xDC;
            keys[";"] = 0xBA; keys["'"] = 0xDE; keys[","] = 0xBC; keys["."] = 0xBE; keys["/"] = 0xBF;
            for (int i = 0; i < 10; i++) keys[i.ToString(CultureInfo.InvariantCulture)] = (ushort)(0x30 + i);
            for (int i = 1; i <= 24; i++) keys["f" + i.ToString(CultureInfo.InvariantCulture)] = (ushort)(0x6F + i);
            for (int i = 0; i < 10; i++) keys["num" + i.ToString(CultureInfo.InvariantCulture)] = (ushort)(0x60 + i);
            keys["num*"] = 0x6A; keys["num+"] = 0x6B; keys["num-"] = 0x6D;
            keys["num."] = 0x6E; keys["num/"] = 0x6F;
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
            try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return "per-monitor-v2"; }
            catch (Exception) { }
            try { if (SetProcessDPIAware()) return "system"; }
            catch (Exception) { }
            return "none";
        }

        public static Rect32 GetVirtualScreen()
        {
            Rect32 rect = new Rect32();
            rect.Left = GetSystemMetrics(SM_XVIRTUALSCREEN);
            rect.Top = GetSystemMetrics(SM_YVIRTUALSCREEN);
            rect.Right = rect.Left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
            rect.Bottom = rect.Top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
            return rect;
        }

        public static Point32 GetCursor()
        {
            Point32 point;
            GetCursorPos(out point);
            return point;
        }

        public static void MoveTo(int x, int y) { SetCursorPos(x, y); }

        public static void MoveSmooth(int x, int y, int durationMs)
        {
            if (durationMs <= 0) { SetCursorPos(x, y); return; }
            Point32 start = GetCursor();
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
            Input input = new Input();
            input.type = INPUT_MOUSE;
            input.u.mi.dwFlags = flag;
            Input[] batch = new Input[] { input };
            SendInput(1, batch, Marshal.SizeOf(typeof(Input)));
        }

        public static void Wheel(int notches, bool horizontal)
        {
            Input input = new Input();
            input.type = INPUT_MOUSE;
            input.u.mi.mouseData = unchecked((uint)(notches * 120));
            input.u.mi.dwFlags = horizontal ? MOUSEEVENTF_HWHEEL : MOUSEEVENTF_WHEEL;
            Input[] batch = new Input[] { input };
            SendInput(1, batch, Marshal.SizeOf(typeof(Input)));
        }

        public static bool SendUnicode(char ch)
        {
            Input[] batch = new Input[2];
            batch[0].type = INPUT_KEYBOARD;
            batch[0].u.ki.wScan = ch;
            batch[0].u.ki.dwFlags = KEYEVENTF_UNICODE;
            batch[1].type = INPUT_KEYBOARD;
            batch[1].u.ki.wScan = ch;
            batch[1].u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
            return SendInput(2, batch, Marshal.SizeOf(typeof(Input))) == 2;
        }

        public static void KeyTap(ushort vk)
        {
            bool extended = IsExtended(vk);
            Input[] batch = new Input[2];
            batch[0].type = INPUT_KEYBOARD;
            batch[0].u.ki.wVk = vk;
            batch[0].u.ki.dwFlags = extended ? KEYEVENTF_EXTENDEDKEY : 0;
            batch[1].type = INPUT_KEYBOARD;
            batch[1].u.ki.wVk = vk;
            batch[1].u.ki.dwFlags = (extended ? KEYEVENTF_EXTENDEDKEY : 0) | KEYEVENTF_KEYUP;
            SendInput(2, batch, Marshal.SizeOf(typeof(Input)));
        }

        private static ushort ResolveKey(string name)
        {
            EnsureKeys();
            string key = name.Trim().ToLowerInvariant();
            ushort code;
            if (keys.TryGetValue(key, out code)) return code;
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
            for (int i = 0; i < raw.Length; i++)
            {
                if (raw[i].Trim().Length == 0) continue;
                ushort vk = ResolveKey(raw[i]);
                if (vk == 0) return "unknown key: " + raw[i].Trim();
                codes.Add(vk);
            }
            if (codes.Count == 0) return "empty key spec";
            for (int i = 0; i < codes.Count - 1; i++)
            {
                Input input = new Input();
                input.type = INPUT_KEYBOARD;
                input.u.ki.wVk = codes[i];
                input.u.ki.dwFlags = IsExtended(codes[i]) ? KEYEVENTF_EXTENDEDKEY : 0;
                Input[] batch = new Input[] { input };
                SendInput(1, batch, Marshal.SizeOf(typeof(Input)));
            }
            KeyTap(codes[codes.Count - 1]);
            for (int i = codes.Count - 2; i >= 0; i--)
            {
                Input input = new Input();
                input.type = INPUT_KEYBOARD;
                input.u.ki.wVk = codes[i];
                input.u.ki.dwFlags = (IsExtended(codes[i]) ? KEYEVENTF_EXTENDEDKEY : 0) | KEYEVENTF_KEYUP;
                Input[] batch = new Input[] { input };
                SendInput(1, batch, Marshal.SizeOf(typeof(Input)));
            }
            return null;
        }

        public class WindowInfo
        {
            public long Hwnd;
            public string Title;
            public int Pid;
            public string Process;
            public int X;
            public int Y;
            public int Width;
            public int Height;
            public bool Minimized;
            public bool Foreground;
        }

        public static List<WindowInfo> ListWindows()
        {
            List<WindowInfo> found = new List<WindowInfo>();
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
                Rect32 rect;
                if (!GetWindowRect(hwnd, out rect)) return true;
                uint rawPid;
                GetWindowThreadProcessId(hwnd, out rawPid);
                WindowInfo item = new WindowInfo();
                item.Hwnd = hwnd.ToInt64();
                item.Title = title;
                item.Pid = unchecked((int)rawPid);
                item.Process = ProcessName(item.Pid);
                item.X = rect.Left;
                item.Y = rect.Top;
                item.Width = rect.Right - rect.Left;
                item.Height = rect.Bottom - rect.Top;
                item.Minimized = IsIconic(hwnd);
                item.Foreground = hwnd == foreground;
                found.Add(item);
                return true;
            }, IntPtr.Zero);
            return found;
        }

        private static string ProcessName(int pid)
        {
            try { return Process.GetProcessById(pid).ProcessName; }
            catch (Exception) { return string.Empty; }
        }

        /// <summary>Cheap visible-window count: no titles, no process lookups.</summary>
        public static int CountWindows()
        {
            int count = 0;
            EnumWindows(delegate(IntPtr hwnd, IntPtr param)
            {
                if (IsWindowVisible(hwnd) && GetWindowTextLength(hwnd) > 0) count++;
                return true;
            }, IntPtr.Zero);
            return count;
        }

        public static WindowInfo Foreground()
        {
            WindowInfo item = new WindowInfo();
            IntPtr hwnd = GetForegroundWindow();
            item.Hwnd = hwnd.ToInt64();
            int length = GetWindowTextLength(hwnd);
            StringBuilder buffer = new StringBuilder(length + 2);
            GetWindowText(hwnd, buffer, buffer.Capacity);
            item.Title = buffer.ToString();
            uint rawPid;
            GetWindowThreadProcessId(hwnd, out rawPid);
            item.Pid = unchecked((int)rawPid);
            item.Process = ProcessName(item.Pid);
            Rect32 rect;
            if (GetWindowRect(hwnd, out rect))
            {
                item.X = rect.Left;
                item.Y = rect.Top;
                item.Width = rect.Right - rect.Left;
                item.Height = rect.Bottom - rect.Top;
            }
            item.Minimized = IsIconic(hwnd);
            item.Foreground = true;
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
                attached = AttachThreadInput(currentThread, foregroundThread, true);
            bool ok = SetForegroundWindow(hwnd);
            if (!ok) ok = BringWindowToTop(hwnd);
            if (attached) AttachThreadInput(currentThread, foregroundThread, false);
            Thread.Sleep(60);
            return GetForegroundWindow() == hwnd;
        }

        public static WindowInfo FindByTitle(string needle)
        {
            if (string.IsNullOrEmpty(needle)) return null;
            string lower = needle.ToLowerInvariant();
            List<WindowInfo> all = ListWindows();
            WindowInfo best = null;
            for (int i = 0; i < all.Count; i++)
            {
                string title = (all[i].Title ?? string.Empty).ToLowerInvariant();
                if (title.Length == 0 || title.IndexOf(lower, StringComparison.Ordinal) < 0) continue;
                if (best == null) best = all[i];
                else if (best.Minimized && !all[i].Minimized) best = all[i];
            }
            return best;
        }

        public class Monitor
        {
            public int X;
            public int Y;
            public int Width;
            public int Height;
            public int WorkX;
            public int WorkY;
            public int WorkWidth;
            public int WorkHeight;
            public bool Primary;
        }

        public static List<Monitor> ListMonitors()
        {
            List<Monitor> monitors = new List<Monitor>();
            EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, delegate(IntPtr monitor, IntPtr hdc, IntPtr clip, IntPtr param)
            {
                MonitorInfo info = new MonitorInfo();
                info.cbSize = Marshal.SizeOf(typeof(MonitorInfo));
                if (GetMonitorInfo(monitor, ref info))
                {
                    Monitor entry = new Monitor();
                    entry.X = info.rcMonitor.Left;
                    entry.Y = info.rcMonitor.Top;
                    entry.Width = info.rcMonitor.Right - info.rcMonitor.Left;
                    entry.Height = info.rcMonitor.Bottom - info.rcMonitor.Top;
                    entry.WorkX = info.rcWork.Left;
                    entry.WorkY = info.rcWork.Top;
                    entry.WorkWidth = info.rcWork.Right - info.rcWork.Left;
                    entry.WorkHeight = info.rcWork.Bottom - info.rcWork.Top;
                    entry.Primary = (info.dwFlags & 1) == 1;
                    monitors.Add(entry);
                }
                return true;
            }, IntPtr.Zero);
            return monitors;
        }
    }

    internal static class Program
    {
        private static readonly JavaScriptSerializer Serializer = new JavaScriptSerializer();

        [STAThread]
        private static void Main()
        {
            Console.OutputEncoding = new UTF8Encoding(false);
            Native.EnableDpiAwareness();
            TextWriter stdout = Console.Out;
            stdout.WriteLine("READY");
            stdout.Flush();
            string line;
            while ((line = Console.In.ReadLine()) != null)
            {
                line = line.Trim();
                if (line.Length == 0) continue;
                string response;
                try
                {
                    string json = Encoding.UTF8.GetString(Convert.FromBase64String(line));
                    Dictionary<string, object> request = Serializer.DeserializeObject(json) as Dictionary<string, object>;
                    if (request == null) throw new InvalidOperationException("request must be a JSON object");
                    string action = GetString(request, "action", string.Empty);
                    Dictionary<string, object> args = null;
                    if (request.ContainsKey("args")) args = request["args"] as Dictionary<string, object>;
                    if (args == null) args = new Dictionary<string, object>();
                    response = Serializer.Serialize(Dispatch(action, args));
                }
                catch (Exception error)
                {
                    Dictionary<string, object> failure = new Dictionary<string, object>();
                    failure["ok"] = false;
                    failure["error"] = error.Message;
                    response = Serializer.Serialize(failure);
                }
                stdout.WriteLine(Convert.ToBase64String(Encoding.UTF8.GetBytes(response)));
                stdout.Flush();
            }
        }

        private static Dictionary<string, object> Dispatch(string action, Dictionary<string, object> args)
        {
            switch (action)
            {
                case "probe": return Probe();
                case "capture": return Capture(args);
                case "move": return Move(args);
                case "click": return Click(args);
                case "drag": return Drag(args);
                case "scroll": return Scroll(args);
                case "type": return TypeText(args);
                case "keys": return Keys(args);
                case "windows": return Windows(args);
                case "activate": return Activate(args);
                case "clipboard": return Clipboard(args);
                default:
                    Dictionary<string, object> unknown = new Dictionary<string, object>();
                    unknown["ok"] = false;
                    unknown["error"] = "unknown action: " + action;
                    return unknown;
            }
        }

        private static Dictionary<string, object> Probe()
        {
            Native.Rect32 screen = Native.GetVirtualScreen();
            Native.Point32 cursor = Native.GetCursor();
            Dictionary<string, object> result = Ok();
            result["host"] = "csharp";
            result["dpi"] = Native.EnableDpiAwareness();
            result["virtualScreen"] = Rect(screen.Left, screen.Top, screen.Right - screen.Left, screen.Bottom - screen.Top);
            result["cursor"] = PointOf(cursor);
            result["foreground"] = WindowOf(Native.Foreground());
            result["monitors"] = Monitors();
            result["windowCount"] = Native.CountWindows();
            return result;
        }

        private static Dictionary<string, object> Capture(Dictionary<string, object> args)
        {
            string path = GetString(args, "path", string.Empty);
            if (path.Length == 0) throw new ArgumentException("capture requires args.path");

            Native.Rect32 screen = Native.GetVirtualScreen();
            int x = screen.Left, y = screen.Top;
            int width = screen.Right - screen.Left, height = screen.Bottom - screen.Top;
            Dictionary<string, object> region = GetObject(args, "region");
            if (region != null)
            {
                x = GetInt(region, "x", x);
                y = GetInt(region, "y", y);
                width = GetInt(region, "width", width);
                height = GetInt(region, "height", height);
            }
            if (width <= 0 || height <= 0) throw new ArgumentException("invalid capture region");

            int grid = GetInt(args, "grid", 0);
            int maxWidth = GetInt(args, "max_width", 1600);
            int maxBytes = GetInt(args, "max_bytes", 4000000);
            long maxPixels = GetLong(args, "max_pixels", 20000000L);
            string format = GetString(args, "format", "auto");

            Bitmap bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb);
            using (Graphics graphics = Graphics.FromImage(bitmap))
            {
                graphics.CopyFromScreen(x, y, 0, 0, new Size(width, height), CopyPixelOperation.SourceCopy);
                if (grid > 0) DrawGrid(graphics, bitmap.Width, bitmap.Height, x, y, grid);
            }

            double factor = 1.0;
            if (maxWidth > 0 && bitmap.Width > maxWidth) factor = (double)maxWidth / (double)bitmap.Width;
            if (maxPixels > 0)
            {
                double pixels = (double)bitmap.Width * (double)bitmap.Height;
                if (pixels > maxPixels)
                {
                    double pixelFactor = Math.Sqrt((double)maxPixels / pixels);
                    if (pixelFactor < factor) factor = pixelFactor;
                }
            }
            if (factor < 1.0 - 1e-9)
            {
                Bitmap scaled = Scale(bitmap, factor);
                bitmap.Dispose();
                bitmap = scaled;
            }

            bool useJpeg;
            if (format == "png") useJpeg = false;
            else if (format == "jpeg" || format == "jpg") useJpeg = true;
            else useJpeg = (long)bitmap.Width * bitmap.Height >= 307200L;

            string mediaType = "image/png";
            long bytes = 0;
            string jpegPath = Path.ChangeExtension(path, ".jpg");
            if (useJpeg)
            {
                int quality = 88;
                do
                {
                    SaveJpeg(bitmap, jpegPath, quality);
                    bytes = new FileInfo(jpegPath).Length;
                    if (bytes <= maxBytes) break;
                    quality -= 12;
                }
                while (quality >= 45);
                if (File.Exists(path)) File.Delete(path);
                path = jpegPath;
                mediaType = "image/jpeg";
            }
            else
            {
                bitmap.Save(path, ImageFormat.Png);
                bytes = new FileInfo(path).Length;
                if (bytes > maxBytes)
                {
                    int quality = 88;
                    do
                    {
                        SaveJpeg(bitmap, jpegPath, quality);
                        long jpegBytes = new FileInfo(jpegPath).Length;
                        if (jpegBytes <= maxBytes)
                        {
                            if (File.Exists(path)) File.Delete(path);
                            path = jpegPath;
                            bytes = jpegBytes;
                            mediaType = "image/jpeg";
                            break;
                        }
                        quality -= 12;
                    }
                    while (quality >= 45);
                }
            }

            int finalWidth = bitmap.Width;
            int finalHeight = bitmap.Height;
            bitmap.Dispose();

            Dictionary<string, object> result = Ok();
            result["host"] = "csharp";
            result["path"] = path;
            result["mediaType"] = mediaType;
            result["bytes"] = bytes;
            result["width"] = finalWidth;
            result["height"] = finalHeight;
            result["region"] = Rect(x, y, width, height);
            result["scale"] = Math.Round((double)finalWidth / (double)width, 6);
            result["grid"] = grid;
            result["cursor"] = PointOf(Native.GetCursor());
            result["foreground"] = WindowOf(Native.Foreground());
            return result;
        }

        private static void DrawGrid(Graphics graphics, int width, int height, int originX, int originY, int step)
        {
            using (Pen pen = new Pen(Color.FromArgb(150, 255, 0, 0), 1))
            using (Font font = new Font("Consolas", 13, FontStyle.Bold))
            using (SolidBrush background = new SolidBrush(Color.FromArgb(170, 0, 0, 0)))
            using (SolidBrush label = new SolidBrush(Color.FromArgb(255, 255, 255, 0)))
            {
                for (int gx = 0; gx < width; gx += step)
                {
                    graphics.DrawLine(pen, gx, 0, gx, height);
                    graphics.FillRectangle(background, gx + 1, 1, 54, 22);
                    graphics.DrawString((originX + gx).ToString(CultureInfo.InvariantCulture), font, label, gx + 2, 2);
                }
                for (int gy = 0; gy < height; gy += step)
                {
                    graphics.DrawLine(pen, 0, gy, width, gy);
                    graphics.FillRectangle(background, 1, gy + 1, 54, 22);
                    graphics.DrawString((originY + gy).ToString(CultureInfo.InvariantCulture), font, label, 2, gy + 2);
                }
            }
        }

        private static Bitmap Scale(Bitmap source, double factor)
        {
            int width = Math.Max(1, (int)Math.Round(source.Width * factor));
            int height = Math.Max(1, (int)Math.Round(source.Height * factor));
            Bitmap target = new Bitmap(width, height, PixelFormat.Format32bppArgb);
            using (Graphics graphics = Graphics.FromImage(target))
            {
                graphics.InterpolationMode = InterpolationMode.Bilinear;
                graphics.PixelOffsetMode = PixelOffsetMode.Half;
                graphics.DrawImage(source, 0, 0, width, height);
            }
            return target;
        }

        private static void SaveJpeg(Bitmap bitmap, string path, int quality)
        {
            ImageCodecInfo codec = null;
            ImageCodecInfo[] encoders = ImageCodecInfo.GetImageEncoders();
            for (int i = 0; i < encoders.Length; i++)
                if (encoders[i].MimeType == "image/jpeg") { codec = encoders[i]; break; }
            using (EncoderParameters parameters = new EncoderParameters(1))
            {
                parameters.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, (long)quality);
                bitmap.Save(path, codec, parameters);
            }
        }

        private static Dictionary<string, object> Move(Dictionary<string, object> args)
        {
            Native.MoveSmooth(GetInt(args, "x", 0), GetInt(args, "y", 0), GetInt(args, "duration_ms", 0));
            Dictionary<string, object> result = Ok();
            result["cursor"] = PointOf(Native.GetCursor());
            return result;
        }

        private static Dictionary<string, object> Click(Dictionary<string, object> args)
        {
            string button = GetString(args, "button", "left");
            int which = button == "right" ? 2 : button == "middle" ? 3 : 1;
            int clicks = Math.Max(1, GetInt(args, "clicks", 1));
            int interval = GetInt(args, "interval_ms", 120);
            if (args.ContainsKey("x") && args.ContainsKey("y"))
                Native.MoveSmooth(GetInt(args, "x", 0), GetInt(args, "y", 0), GetInt(args, "duration_ms", 0));
            for (int i = 0; i < clicks; i++)
            {
                Native.Button(which, true);
                Thread.Sleep(30);
                Native.Button(which, false);
                if (i < clicks - 1) Thread.Sleep(interval);
            }
            Dictionary<string, object> result = Ok();
            result["button"] = button;
            result["clicks"] = clicks;
            result["cursor"] = PointOf(Native.GetCursor());
            result["foreground"] = WindowOf(Native.Foreground());
            return result;
        }

        private static Dictionary<string, object> Drag(Dictionary<string, object> args)
        {
            Dictionary<string, object> from = GetObject(args, "from");
            Dictionary<string, object> to = GetObject(args, "to");
            if (from == null || to == null) throw new ArgumentException("drag requires args.from and args.to");
            string button = GetString(args, "button", "left");
            int which = button == "right" ? 2 : button == "middle" ? 3 : 1;
            int duration = GetInt(args, "duration_ms", 400);
            Native.MoveSmooth(GetInt(from, "x", 0), GetInt(from, "y", 0), 0);
            Thread.Sleep(60);
            Native.Button(which, true);
            Thread.Sleep(60);
            Native.MoveSmooth(GetInt(to, "x", 0), GetInt(to, "y", 0), duration);
            Thread.Sleep(80);
            Native.Button(which, false);
            Dictionary<string, object> result = Ok();
            result["cursor"] = PointOf(Native.GetCursor());
            return result;
        }

        private static Dictionary<string, object> Scroll(Dictionary<string, object> args)
        {
            int delta = GetInt(args, "delta", -3);
            bool horizontal = GetBool(args, "horizontal", false);
            if (args.ContainsKey("x") && args.ContainsKey("y"))
                Native.MoveSmooth(GetInt(args, "x", 0), GetInt(args, "y", 0), 0);
            Native.Wheel(delta, horizontal);
            Dictionary<string, object> result = Ok();
            result["delta"] = delta;
            result["horizontal"] = horizontal;
            return result;
        }

        private static Dictionary<string, object> TypeText(Dictionary<string, object> args)
        {
            string text = GetString(args, "text", string.Empty);
            string method = GetString(args, "method", "type");
            int interval = GetInt(args, "interval_ms", 0);
            if (method == "paste")
            {
                SetClipboardText(text);
                Thread.Sleep(80);
                string error = Native.PressCombo("ctrl+v");
                if (error != null) throw new InvalidOperationException(error);
                Dictionary<string, object> pasted = Ok();
                pasted["method"] = "paste";
                pasted["length"] = text.Length;
                return pasted;
            }
            string normalized = text.Replace("\r\n", "\n");
            int sent = 0;
            for (int i = 0; i < normalized.Length; i++)
            {
                char ch = normalized[i];
                if (ch == '\n') Native.KeyTap(0x0D);
                else Native.SendUnicode(ch);
                sent++;
                if (interval > 0) Thread.Sleep(interval);
                else if (sent % 40 == 0) Thread.Sleep(15);
            }
            Dictionary<string, object> result = Ok();
            result["method"] = "type";
            result["length"] = text.Length;
            return result;
        }

        private static Dictionary<string, object> Keys(Dictionary<string, object> args)
        {
            string spec = GetString(args, "keys", string.Empty);
            if (spec.Length == 0) throw new ArgumentException("keys requires args.keys");
            int repeat = Math.Max(1, GetInt(args, "repeat", 1));
            for (int i = 0; i < repeat; i++)
            {
                string error = Native.PressCombo(spec);
                if (error != null) throw new InvalidOperationException(error);
                if (i < repeat - 1) Thread.Sleep(60);
            }
            Dictionary<string, object> result = Ok();
            result["keys"] = spec;
            result["repeat"] = repeat;
            return result;
        }

        private static Dictionary<string, object> Windows(Dictionary<string, object> args)
        {
            string filter = GetString(args, "filter", string.Empty);
            List<Native.WindowInfo> all = Native.ListWindows();
            List<object> rows = new List<object>();
            string lower = filter.ToLowerInvariant();
            for (int i = 0; i < all.Count; i++)
            {
                Native.WindowInfo item = all[i];
                if (lower.Length > 0)
                {
                    bool inTitle = item.Title != null && item.Title.ToLowerInvariant().IndexOf(lower, StringComparison.Ordinal) >= 0;
                    bool inProcess = item.Process != null && item.Process.ToLowerInvariant().IndexOf(lower, StringComparison.Ordinal) >= 0;
                    if (!inTitle && !inProcess) continue;
                }
                rows.Add(WindowOf(item));
            }
            Dictionary<string, object> result = Ok();
            result["count"] = rows.Count;
            result["windows"] = rows;
            return result;
        }

        private static Dictionary<string, object> Activate(Dictionary<string, object> args)
        {
            long handle;
            if (args.ContainsKey("hwnd"))
            {
                handle = GetLong(args, "hwnd", 0);
            }
            else
            {
                string title = GetString(args, "title", string.Empty);
                if (title.Length == 0) throw new ArgumentException("activate requires hwnd or title");
                Native.WindowInfo match = Native.FindByTitle(title);
                if (match == null) throw new ArgumentException("no window matching '" + title + "'");
                handle = match.Hwnd;
            }
            bool ok = Native.Activate(handle);
            Thread.Sleep(120);
            Dictionary<string, object> result = Ok();
            result["ok"] = ok;
            result["activated"] = ok;
            result["foreground"] = WindowOf(Native.Foreground());
            return result;
        }

        private static Dictionary<string, object> Clipboard(Dictionary<string, object> args)
        {
            string mode = GetString(args, "mode", "read");
            if (mode == "write")
            {
                string text = GetString(args, "text", string.Empty);
                SetClipboardText(text);
                Dictionary<string, object> written = Ok();
                written["length"] = text.Length;
                return written;
            }
            string value = GetClipboardText();
            Dictionary<string, object> result = Ok();
            result["text"] = value;
            return result;
        }

        private static void SetClipboardText(string text)
        {
            Exception last = null;
            for (int attempt = 0; attempt < 4; attempt++)
            {
                try { System.Windows.Forms.Clipboard.SetText(text); return; }
                catch (Exception error) { last = error; Thread.Sleep(60); }
            }
            throw last;
        }

        private static string GetClipboardText()
        {
            for (int attempt = 0; attempt < 4; attempt++)
            {
                try
                {
                    return System.Windows.Forms.Clipboard.ContainsText()
                        ? System.Windows.Forms.Clipboard.GetText()
                        : string.Empty;
                }
                catch (Exception) { Thread.Sleep(60); }
            }
            return string.Empty;
        }

        private static Dictionary<string, object> Ok()
        {
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["ok"] = true;
            return result;
        }

        private static Dictionary<string, object> Rect(int x, int y, int width, int height)
        {
            Dictionary<string, object> rect = new Dictionary<string, object>();
            rect["x"] = x;
            rect["y"] = y;
            rect["width"] = width;
            rect["height"] = height;
            return rect;
        }

        private static Dictionary<string, object> PointOf(Native.Point32 point)
        {
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["x"] = point.X;
            result["y"] = point.Y;
            return result;
        }

        private static Dictionary<string, object> WindowOf(Native.WindowInfo window)
        {
            if (window == null) return null;
            Dictionary<string, object> result = new Dictionary<string, object>();
            result["hwnd"] = window.Hwnd;
            result["title"] = window.Title ?? string.Empty;
            result["pid"] = window.Pid;
            result["process"] = window.Process ?? string.Empty;
            result["x"] = window.X;
            result["y"] = window.Y;
            result["width"] = window.Width;
            result["height"] = window.Height;
            result["minimized"] = window.Minimized;
            result["foreground"] = window.Foreground;
            return result;
        }

        private static List<object> Monitors()
        {
            List<Native.Monitor> all = Native.ListMonitors();
            List<object> rows = new List<object>();
            for (int i = 0; i < all.Count; i++)
            {
                Dictionary<string, object> entry = new Dictionary<string, object>();
                entry["x"] = all[i].X;
                entry["y"] = all[i].Y;
                entry["width"] = all[i].Width;
                entry["height"] = all[i].Height;
                entry["workX"] = all[i].WorkX;
                entry["workY"] = all[i].WorkY;
                entry["workWidth"] = all[i].WorkWidth;
                entry["workHeight"] = all[i].WorkHeight;
                entry["primary"] = all[i].Primary;
                rows.Add(entry);
            }
            return rows;
        }

        private static string GetString(Dictionary<string, object> source, string key, string fallback)
        {
            object value;
            if (source == null || !source.TryGetValue(key, out value) || value == null) return fallback;
            return Convert.ToString(value, CultureInfo.InvariantCulture);
        }

        private static int GetInt(Dictionary<string, object> source, string key, int fallback)
        {
            object value;
            if (source == null || !source.TryGetValue(key, out value) || value == null) return fallback;
            try { return Convert.ToInt32(value, CultureInfo.InvariantCulture); }
            catch (Exception) { return fallback; }
        }

        private static long GetLong(Dictionary<string, object> source, string key, long fallback)
        {
            object value;
            if (source == null || !source.TryGetValue(key, out value) || value == null) return fallback;
            try { return Convert.ToInt64(value, CultureInfo.InvariantCulture); }
            catch (Exception) { return fallback; }
        }

        private static bool GetBool(Dictionary<string, object> source, string key, bool fallback)
        {
            object value;
            if (source == null || !source.TryGetValue(key, out value) || value == null) return fallback;
            if (value is bool) return (bool)value;
            string text = Convert.ToString(value, CultureInfo.InvariantCulture);
            return string.Equals(text, "true", StringComparison.OrdinalIgnoreCase);
        }

        private static Dictionary<string, object> GetObject(Dictionary<string, object> source, string key)
        {
            object value;
            if (source == null || !source.TryGetValue(key, out value)) return null;
            return value as Dictionary<string, object>;
        }
    }
}
