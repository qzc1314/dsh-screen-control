# dsh-screen-control

[![build](https://github.com/qzc1314/dsh-screen-control/actions/workflows/build.yml/badge.svg)](https://github.com/qzc1314/dsh-screen-control/actions/workflows/build.yml)

Screen control for [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness): let any
conversation **see the screen** and drive the **real mouse and keyboard** on Windows.

No native npm modules. No 63 MB driver download. No external service. Every action is
performed by Windows itself (`user32` / GDI) from a single small executable that is compiled
locally with the C# compiler already present in .NET Framework.

> 中文说明见 [README.zh-CN.md](README.zh-CN.md)。

## Why another computer-use plugin

The existing DeepSeek Harness computer-use plugins wrap [cua-driver](https://github.com/trycua/cua):
a 63 MB Rust binary that is fetched over the network on first run and driven through a
long-lived daemon. That is a good engine, but it is a heavy dependency for "click that button
for me", it needs a version handshake, and its Windows support is untested upstream.

This plugin takes the opposite trade-off: **the smallest possible install, no network at
runtime, everything visible in the source you just cloned.**

| | dsh-screen-control | cua-driver based plugins |
|---|---|---|
| Runtime dependency | none (Win32 + .NET Framework) | 63 MB binary + daemon |
| First run | compiles a ~40 KB exe locally (~4 s, once) | downloads the engine |
| Network at runtime | never | driver update checks |
| Host process | 16 MB resident | Rust daemon |
| Windows support | the platform it targets | marked untested by its author |
| Virtual cursor animation | no (moves the real cursor) | yes |

## Tools

| Tool | What it does |
| --- | --- |
| `screen_capture` | Screenshot of the desktop or a region, returned as an image the model can see, together with the exact image→screen coordinate mapping, cursor position and foreground window. Optional labelled coordinate grid. |
| `screen_info` | Virtual screen bounds, monitors, cursor, foreground window. Cheap layout probe. |
| `mouse_move` | Move the cursor, instantly or with a visible glide. |
| `mouse_click` | Left / right / middle, single or multi-click, at the cursor or at `x`/`y`. |
| `mouse_drag` | Press, glide, release — sliders, selections, drag and drop. |
| `mouse_scroll` | Vertical or horizontal wheel scrolling over a point. |
| `keyboard_type` | Real Unicode keystrokes (Chinese included), or clipboard paste for long text. |
| `keyboard_keys` | Chords such as `ctrl+s`, `alt+tab`, `win+r`, `enter`, `f5`. |
| `window_list` | Visible top-level windows with titles, processes, handles and rectangles. |
| `window_activate` | Bring a window to the foreground by handle or title. |
| `clipboard_read` / `clipboard_write` | Read or replace clipboard text. |

## Install

From a checkout:

```powershell
dsh plugin --profile desktop add <path-to-this-directory>
```

Or install the directory as a bundle through the Plugin Manager. The plugin has no
dependencies and no install scripts.

The compiled host is built on first use and cached in
`%LOCALAPPDATA%\dsh-screen-control\bin`. If the build cannot run, the plugin silently falls
back to the bundled PowerShell helper, which implements the same protocol.

## Performance

Measured on Windows 11, 1920×1200, single monitor, warm harness session:

| Operation | Native host | PowerShell fallback |
| --- | --- | --- |
| Cold start (first call) | **68 ms** | 2,473 ms |
| Screenshot, 1600 px wide JPEG | **94–113 ms** | 113–129 ms |
| Screenshot, native 1920×1200 | **45 ms** | 57 ms |
| Mouse move | **1–3 ms** | 9 ms |
| Key chord | **15 ms** | ~40 ms |
| Window list | **63 ms** | 87 ms |
| Layout probe | **5 ms** | 5 ms |
| Resident memory | **16 MB** | 88 MB |

Screenshots default to JPEG quality 88 when the image is at least 0.3 MP and PNG otherwise:
on UI content JPEG encodes about six times faster than PNG and produces roughly a fifth of
the bytes, which matters more than the last few percent of text sharpness.

## Coordinate model

Everything is in **virtual-screen pixels** — the same space `screen_capture` reports and
`mouse_click` accepts. When the returned image is downscaled, the capture result states the
scale and the exact conversion, so `x = region.x + round(u / scale)`. With `grid: true` the
image carries labelled gridlines in absolute screen coordinates instead.

## Architecture

```
DSH host (Node)
   └─ index.js ............ tool schemas, image attachments, one long-lived child
        ├─ dsh-screen-control.exe   preferred: compiled C# host (scripts/desktop.cs)
        └─ desktop.ps1              fallback: same protocol, PowerShell 5.1
```

Both hosts speak the same line protocol on stdio:

```
stdout: READY
stdin : base64(utf8({"action":"capture","args":{...}}))
stdout: base64(utf8({"ok":true,"path":"...","mediaType":"image/jpeg",...}))
```

That keeps the Node side free of Win32 code and makes the host testable on its own.

## Limitations

- **Windows only.** Other platforms keep the tools registered, but every call reports that the
  desktop is unsupported.
- **Secure desktop is out of reach.** UAC prompts, the lock screen and DRM-protected surfaces
  cannot be captured or driven from a normal user process. Only a hardware capture device gets
  around that.
- **It really moves your cursor and types your keyboard.** No virtual cursor, no confirmation
  dialog. Do not hand this to a model you would not trust with your desktop.
- Clipboard operations need a responsive window station; they retry briefly and then fail.

## Development

```powershell
powershell -ExecutionPolicy Bypass -File scripts/build.ps1   # compile the host
```

The script prints the resulting executable path. `scripts/desktop.cs` is a single file: no
project file, no NuGet restore, no network.

## License

MIT. See [LICENSE](LICENSE).
