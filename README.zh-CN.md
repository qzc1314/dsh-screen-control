# dsh-screen-control

给 DeepSeek Harness 装上眼睛和手：任意对话都能**看见屏幕**，并用**真实鼠标键盘**操作 Windows。

没有原生 npm 模块，没有 63 MB 驱动下载，运行时不联网。所有动作由 Windows 自己
（`user32` / GDI）通过一个本地编译的小程序执行——用的是 .NET Framework 自带的 C# 编译器。

> English: [README.md](README.md)

## 为什么还要再造一个

现有的 DSH computer-use 插件基本都是 [cua-driver](https://github.com/trycua/cua) 的封装：
一个 63 MB 的 Rust 二进制，首次运行联网下载，常驻 daemon。引擎本身不错，但为了
"帮我点一下那个按钮"引入这么重的依赖、还要做版本握手，而且作者自己标注 Windows 未实测。

这个插件走相反的取舍：**安装体积最小、运行时零联网、逻辑全部在你克隆的源码里。**

| | dsh-screen-control | 基于 cua-driver 的插件 |
|---|---|---|
| 运行时依赖 | 无（Win32 + .NET Framework） | 63 MB 二进制 + daemon |
| 首次运行 | 本地编译约 40 KB 的 exe（约 4 秒，一次性） | 下载引擎 |
| 运行时联网 | 从不 | 更新检查 |
| 宿主进程 | 常驻 16 MB | Rust daemon |
| Windows 支持 | 就是它的目标平台 | 上游标注未实测 |
| 虚拟光标动画 | 无（直接移动真实光标） | 有 |

## 工具

| 工具 | 作用 |
| --- | --- |
| `screen_capture` | 截图（全屏或区域），以图片形式返回给模型，同时给出图像→屏幕坐标映射、光标位置、前台窗口；可选坐标网格。 |
| `screen_info` | 虚拟屏幕尺寸、显示器、光标、前台窗口。开销极低。 |
| `mouse_move` | 移动光标，可瞬间可滑行。 |
| `mouse_click` | 左/右/中键，单击或连击，可指定 `x`/`y`。 |
| `mouse_drag` | 按下、滑行、松开——拖滑块、框选、拖放。 |
| `mouse_scroll` | 垂直或水平滚轮。 |
| `keyboard_type` | 真实 Unicode 按键（支持中文），长文本可走剪贴板粘贴。 |
| `keyboard_keys` | 组合键：`ctrl+s`、`alt+tab`、`win+r`、`enter`、`f5`。 |
| `window_list` | 可见顶层窗口的标题、进程、句柄、位置。 |
| `window_activate` | 按句柄或标题把窗口带到前台。 |
| `clipboard_read` / `clipboard_write` | 读/写剪贴板文本。 |

## 安装

```powershell
dsh plugin --profile desktop add <插件目录>
```

或通过插件管理器把目录作为 bundle 安装。本插件无依赖、无安装脚本。

编译出的宿主首次使用时构建，缓存于 `%LOCALAPPDATA%\dsh-screen-control\bin`。
如果构建失败，插件会静默回退到内置的 PowerShell 实现（协议相同）。

## 性能

Windows 11、1920×1200、单显示器、会话已预热时实测：

| 操作 | 原生宿主 | PowerShell 回退 |
| --- | --- | --- |
| 冷启动（首次调用） | **68 ms** | 2,473 ms |
| 截图 1600px 宽 JPEG | **94–113 ms** | 113–129 ms |
| 截图原生 1920×1200 | **45 ms** | 57 ms |
| 鼠标移动 | **1–3 ms** | 9 ms |
| 组合键 | **15 ms** | 约 40 ms |
| 窗口列表 | **63 ms** | 87 ms |
| 布局探测 | **5 ms** | 5 ms |
| 常驻内存 | **16 MB** | 88 MB |

截图在像素数 ≥ 0.3 MP 时默认用 JPEG（质量 88），更小的区域用 PNG：界面截图 JPEG 编码
比 PNG 快约 6 倍、体积约为 1/5，比最后那点文字锐度划算得多。

## 坐标模型

全部使用**虚拟屏幕像素**，与 `screen_capture` 报告、`mouse_click` 接受的是同一个坐标系。
图片被缩放时，返回值会给出比例和换算公式：`x = region.x + round(u / scale)`。
加 `grid: true` 会在图上画出带绝对屏幕坐标标签的网格线。

## 架构

```
DSH 宿主 (Node)
   └─ index.js ............ 工具 schema、图片附件、一个常驻子进程
        ├─ dsh-screen-control.exe   首选：编译后的 C# 宿主（scripts/desktop.cs）
        └─ desktop.ps1              回退：同一协议，PowerShell 5.1
```

两个宿主使用同一套 stdio 行协议：

```
stdout: READY
stdin : base64(utf8({"action":"capture","args":{...}}))
stdout: base64(utf8({"ok":true,"path":"...","mediaType":"image/jpeg",...}))
```

这样 Node 侧完全不含 Win32 代码，宿主也可以单独测试。

## 限制

- **只支持 Windows。** 其他平台工具仍会注册，但每次调用都会明确报错。
- **进不去安全桌面。** UAC 弹窗、锁屏、DRM 保护画面，普通用户进程既截不到也点不了。
  只有硬件采集卡能绕过。
- **它会真的动你的光标和键盘。** 没有虚拟光标，没有二次确认弹窗。别把它交给一个
  你不信任的模型。
- 剪贴板操作需要可用的窗口站；会短暂重试，然后报错。

## 开发

```powershell
powershell -ExecutionPolicy Bypass -File scripts/build.ps1
```

脚本会打印产物路径。`scripts/desktop.cs` 是单文件，没有项目文件、没有 NuGet 还原。

## 许可

MIT，见 [LICENSE](LICENSE)。
