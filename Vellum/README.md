# Vellum 1.3.3 · 壁纸写入链路（部分开源）

这里放的是 **Vellum 壁纸导入的写入链路源码** —— 也就是界面上那两个模式：

- **兼容模式**（`compatible`）：从最新的漏洞通道开始按优先级依次尝试，当前通道失败自动切下一条，成功即停。
- **完整模式**（`full`）：把全部通道依次走完，不因成功或失败中断，全部结束后统一重启一次（转菊花）。

This directory contains the source of Vellum's wallpaper write path — the two run modes you
see in the app: **compatibility** (try channels in priority order, stop at the first success)
and **full** (walk every channel, then respawn once at the end).

安装包仍然只在 [Releases](https://github.com/hjbbn146/vellum/releases/latest) 下载。
Installers live in [Releases](https://github.com/hjbbn146/vellum/releases/latest).

---

## 这里有什么 / What's included

| 路径 | 内容 |
|---|---|
| `Sources/Wallpaper/WallpaperChannelRouter.swift` | 通道注册表、设备分级、取权原语、两种运行模式的调度，以及 hotd0g 逃逸的调用面 |
| `Sources/Wallpaper/WallpaperInjection.swift` | 按系统版本生成写入方案（iOS 27 只写旧版 descriptor，iOS 18–26 双写），写入方式枚举与需求提示 |
| `Sources/Wallpaper/PosterBoardContainer.swift` | 定位 PosterBoard 容器：hotd0g 扫描 / store-scan（fsgetpath 反查 inode）/ inode 枚举 / LaunchServices |
| `Sources/Wallpaper/InjectedWallpaperStore.swift` | 安装账本：记录每条壁纸写到了哪个容器、generation、扩展 ID、随机目录名，只删自己写的东西 |
| `Sources/Wallpaper/AirliftWallpaperWriter.swift` | 经 AirTraffic / AFC 的写入器 |
| `Sources/Wallpaper/PosterBoardRefresher.swift` | 重启 / 刷新 PosterBoard |
| `Sources/Wallpaper/DepthEffectPatcher.swift` | 锁屏景深效果（Depth Effect）相关处理 |
| `Sources/Wallpaper/CarrierFolderSheet.swift` | 壁纸载体（宿主机路径伪造起点）的选择界面 |
| `Sources/Wallpaper/WallpaperChannelView.swift` | 通道自检页：连接 / 预热 / 容器 / 取权 / 库类型 / 真实写入探针 |
| `Sources/Sandbox/MCM27.swift` | class-7 租约与 class-13 穿越（containermanagerd） |
| `Sources/Sandbox/BadQuery.swift` | `bad_query` 原语的 Swift 封装 |
| `Sources/Bridge/*` | 上面两个原语与 hotd0g 逃逸的 C / Objective-C 实现，含桥接头 |
| `Docs/modes-zh.md` | 两种模式的差别、11 条通道与原语、容器定位的四种途径 |
| `NOTICE.md` / `LICENSES/` | 组件归属与许可原文 |

## 这里没有什么 / What's NOT included

按既定范围，**下面这些不在开源范围**：

- App 主体：`AppViewModel`、`ContentView`、`TendiesEngine`、主题 / 图标 / 定位 / 系统调整等全部业务与界面代码
- **内置库导入**（`builtinRestore`）与**完整备份导入**（`fullRestore`）—— 整条恢复刷链路（`Sources/App/Restore/`）
- 内置空白壁纸库资产（`builtin_base.sqlite3`）与任何随包分发的数据文件
- 内核直刷通道所依赖的第三方内核组件（`Sources/Bridge/KernelDirect/`）
- Rust 核心 `AirliftFFC`（第三方 MIT 二进制）、界面资源、壁纸库资源、多语言字符串表

`WallpaperInjection.swift` 的枚举里能看到全部四个写入方式的名称（兼容 / 完整 / 内置库 / 完整备份），
但只有前两条的实现随源码公开 —— 后两条的实现在未公开的恢复刷链路里。枚举保留原样是为了让这份代码
和线上安装包对得上，不是暗示它们也开源。

Not open sourced, by design: the app shell and all feature/UI code, the restore-flash path
(`builtinRestore` / `fullRestore`), the bundled blank wallpaper database asset, the third-party
kernel components behind the kernel-direct channel, the AirliftFFC binary, and all UI assets.
The injection-method enum still lists all four method names so this excerpt stays honest about
the shipped build; only the first two are implemented here.

## 能直接编译吗 / Can it be built?

**不能。** 这是一份可审计的实现节选，不是可复现安装包的工程：

- 缺 App 层类型（`DiagLog`、模型、账本之外的胶水代码）；
- 缺 `AirliftFFC` 静态库（`import AirliftFFI`）；
- 内核直刷通道引用的 `KernelDirect` 未包含；
- 没有 Xcode 工程、plist、entitlements 与资源。

**No.** This is an auditable excerpt, not a reproducible project: the app-layer types, the
AirliftFFC binary, the kernel-direct component, the Xcode project, plists and assets are absent.

## 许可 / License

本工程含 GPL-3.0 组件（`bad_query.c` 来自 3105 / 酷卡；`Hotd0gShim.m` 来自 hotd0g），
整合后按 **GPL-3.0** 分发，原文见 [`LICENSES/GPL-3.0.txt`](LICENSES/GPL-3.0.txt)，
组件来源与修改说明见 [`NOTICE.md`](NOTICE.md)。

The combined work is distributed under **GPL-3.0**; see `NOTICE.md` for attribution and
`LICENSES/` for the full texts.

## 免责 / Disclaimer

仅供在**自己拥有**的设备上研究与个性化使用。沙盒逃逸、容器写入与系统服务重启都可能让设备
进入异常状态，请先备份，风险自担。不要在他人设备上使用。

For personal research on devices you own. Sandbox escapes and container writes can break a
device — back up first, use at your own risk.
