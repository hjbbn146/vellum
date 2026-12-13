# Vellum Tools

iPhone 个性化工具集，两个 App 放在一个仓库里：**Vellum 1.3.4**（壁纸 / 图标 / 系统调整）与 **SigCheck 1.3 签名查询**（完全开源）。

Two iPhone utilities in one repository: **Vellum 1.3.4** (wallpapers, icons, system tweaks) and **SigCheck 1.3** (signing inspector, fully open source).

[![Latest release](https://img.shields.io/github/v/release/hjbbn146/vellum?label=download)](https://github.com/hjbbn146/vellum/releases/latest)

---

## 下载 / Download

所有安装包都在 **Releases** 页面：[github.com/hjbbn146/vellum/releases/latest](https://github.com/hjbbn146/vellum/releases/latest)

| 文件 | 说明 | Notes |
|---|---|---|
| `Vellum-1.3.4.ipa` | 完整版（带隧道扩展），未签名；**必须改 Bundle ID** 后用自己的证书签 | Full build, unsigned; change the bundle id before signing |
| `SigCheck-1.3-unsigned.ipa` | 签名查询，未签名，自己签 | Signing inspector, unsigned |

> 两个 IPA 都是**未签名**的，必须自己签（全能签 / Sideloadly / TrollStore 等）。
> Both IPAs are **unsigned** — sign them yourself.

---

## Vellum 1.3.4

iPhone 上的「壁纸 + 图标 + 系统开关」工具。**部分开源**：壁纸写入的「兼容模式 / 完整模式」链路公开在 [`Vellum/`](Vellum/)，其余模块只发布编译好的安装包。

An iPhone tool for wallpapers, icons and system toggles. **Partially open source**: the wallpaper write path behind compatibility / full mode lives in [`Vellum/`](Vellum/); everything else ships as binaries only.

### 支持交互壁纸导入 / Interactive wallpaper import

- **PosterBoard 壁纸库导入**：把 `.tendies` 壁纸包写进系统壁纸库，锁屏直接可用
- **实况照片壁纸**：静态图 → 实况照片 → 设为锁屏，点亮屏幕按住即可播放
- **CarPlay 壁纸**：按车机尺寸裁切后直接替换缓存
- **壁纸载体**：导入前选一个「文件」里的文件夹当载体，宿主机路径用它伪造
- **通道自检**：连接 / 预热 / 容器 / 取权 / 库类型 / 真实写入探针，每一步都给结论

英文模式与中文模式界面一致（跟随系统语言）。

- PosterBoard library import: writes `.tendies` packs straight into the system wallpaper store
- Live Photo wallpapers: still image → Live Photo → lock screen, press and hold to play
- CarPlay wallpapers: cropped to the head-unit size, replaces the cache in place
- Carrier folder: pick a folder in Files as the carrier for the spoofed host path
- Channel self-check: connect → warm-up → container → grant → library type → real write probe

### 1.3.4 改了什么 / What changed in 1.3.4

**① 多语言真正跟随系统**（1.3.3 里写了 en.lproj 但系统读不到）：

- `.lproj` 是 folder reference 进来的，xcodebuild 不编译 `.strings`，包里是 UTF-8 纯文本 → 打包时统一 `plutil -convert binary1`，现在两张表都是 Apple binary property list
- `CFBundleDevelopmentRegion` 从 `zh-Hans` 改成 `en`，日语 / 法语等未覆盖语言不再 fallback 到中文
- 词条 699 → **892**（补 159 条界面文案 + 34 条枚举值），`zh-Hans` 逐条自映射且 key 集合与 `en` 完全一致
- `Text(x.rawValue)` 改为 `LocalizedStringKey`，语言 / 切片 / 静音步骤等下拉框不再是中文

**② 通道不再限制**：`legacyEscapesDisabled` 默认 `false`（并一次性清掉旧版写入的 `true`）。队列变成 hotd0g 第 1 → WorseQuery → class-13 → 付费证书 class-7 → 容器枚举 → inode 枚举 → 老 bad_query → AirTraffic → class-2 → 回环 → 内核直刷；兼容模式失败自动切下一条。系统调整在 worse_query 之后补了 class-13 兜底。

**③ 系统调整的「图标工坊」入口隐藏**（实现代码保留，`showIconStudio = false`）。

### 1.3.3 修了什么 / What changed in 1.3.3

「**第一次能导入，第二次报没有权限保存到 PRBPosterExtensionDataStore**」：
取权回来的 `ok` 只说明「daemon 给了 wrapper」，不代表这一层写得动。一条只读的
wrapper、或签在父目录而不递归的扩展，会让自检显示「可读写」、真正建文件时才 513。

- **可写复核**：判「已覆盖」从只问 `R_OK` 改为 `R_OK + W_OK`；不可写就不算覆盖，重新取权
- **假覆盖作废 + 重试**：写入被拒时作废覆盖记录、重新签一次再写；还不行就逐层往上改签（最多 3 层）
- **修正错原语**：建完壁纸库目录后又走回旧的 `bad_query`（hotd0g 单通道模式下必然 -6/-3），改为按当前通道取权
- **载体自愈**：载体记录还在但文件夹被删了，自动重建，不再带着空载体硬跑

### 1.3.2 修了什么 / What changed in 1.3.2

新系统（27.x RC）上「hotd0g 显示可用、却报缺少 PosterBoard 容器路径」的那一类失败：

- 新增 **store-scan**：`fsgetpath` 按 inode 反查 `PRBPosterExtensionDataStore`，再由 store 路径回溯容器根 —— 这条定位路不需要读权限，绕开 `readdir`、containermanagerd 与 LaunchServices
- 库类型判据放宽：不再「认不出 SQLite 就一票否决」，写得动 + 目录在就算候选，排序改为 live 优先 → mtime → 条目数
- 壁纸库目录**只在确认存在时才缓存**，修掉「没权限时把错误路径永久缓存」的隐性 bug
- 自检页新增 **「容器路径（手动）」**：粘贴旧路径 → 校验并使用 / 复制当前路径 / 清空缓存

### 其它功能 / Other features

- **图标工坊**：搜索已安装 App 的 bundle id，直接换桌面图标
- **钱包卡面 / 密码键盘主题**：导入 `.passthm`，或从一张图切出全部按键
- **虚拟定位 / 地图路线**：地图选点、GPX 导入导出、步行与驾车路线
- **系统调整**：AOD、开发者模式、温控与更新屏蔽、版本号伪装等（对齐 Nugget 思路）
- **局域网互传**、桌面小组件、快捷指令自动清理

Icon Studio, wallet passes & passcode-keyboard themes, location spoofing with GPX routes,
system tweaks (AOD, developer mode, thermal/update control), LAN transfer, widget, Shortcuts cleanup.

### 安装 / Install

1. 卸载旧版（包名不变，覆盖安装也可以，但换签名后建议先卸载）
2. 用全能签 / Sideloadly 签 `Vellum-1.3.4.ipa`
3. **必须改 Bundle ID** —— 主 App、`.Tunnel`、`.PhotoWidget` 三个一起改，保持从属关系（例如 `com.你的名字.vellum` / `.Tunnel` / `.PhotoWidget`）
4. **用改完包名的包重新签名再安装** —— 沿用原包名安装，交互式壁纸导入用不了（壁纸通道会校验「签名身份 = TeamID + 包名」）

---

## Vellum 开源范围 / Open-source scope

| 已公开 | 未公开 |
|---|---|
| 兼容模式 / 完整模式的调度（`WallpaperChannelRouter`） | App 主体、界面与全部其它业务模块 |
| 版本自适应写入方案（`WallpaperInjection`） | 内置库导入 / 完整备份导入（恢复刷链路） |
| 容器定位四途径（`PosterBoardContainer`） | 内置空白壁纸库资产 |
| 安装账本、写入器、PosterBoard 刷新、自检页 | 内核直刷所依赖的第三方内核组件 |
| class-7 / class-13 与 hotd0g 的原语实现 | AirliftFFC 二进制核心与所有资源文件 |

这份源码是**可审计的实现节选，不能独立编译**成安装包。两种模式的差别、11 条通道与原语、容器定位的四种途径，见 [`Vellum/Docs/modes-zh.md`](Vellum/Docs/modes-zh.md)。

This is an auditable excerpt, not a buildable project. See [`Vellum/Docs/modes-zh.md`](Vellum/Docs/modes-zh.md) for how the two modes and the channel registry work.

---

## SigCheck 1.3 · 签名查询（开源 / Open source）

一屏回答一个问题：**这台手机上的这个 App，到底是「谁」签的。**

If the wallpaper channel fails, this tells you why: signing identity vs. bundle id, wildcard App IDs, Siri entitlement, MCM identity — plus the full entitlement list of the installed signature.

- 签名身份 `application-identifier` 与 App 包名并排对比，一眼看出是否一致
- 通配符 App ID / Siri 能力 / MCM 身份逐项体检
- **App ID 一键复制**（只复制这一个值）
- **签名证书全部权限**：折叠展示，展开看每一条 entitlement，可一键复制
- 签名报告一键复制，方便发给别人对比

源码：**[SigCheck/](SigCheck/)** · MIT License · 用 GitHub Actions 在 macOS 上直接编译（`swiftc`，无 Xcode 工程）

Source: **[SigCheck/](SigCheck/)** · MIT · built on GitHub Actions with plain `swiftc`.

### 为什么壁纸通道会失败 / Why the wallpaper channel fails

| 检查项 | 合格 | 不合格的后果 |
|---|---|---|
| 签名身份 = TeamID + App ID | 与 `CFBundleIdentifier` 一字不差 | siriactionsd 直接断连，任何路径都超时 |
| App ID | 显式（不是 `TEAM.*`） | SiriKit 不认通配符，hotd0g 必被拒 |
| Siri 能力 `com.apple.developer.siri` | 有 | daemon 门口就被拒；免费 Apple ID 个人团队永远没有 |
| MCM 身份 `com.apple.MobileHouseArrest` | 有（可替代 Siri） | 只剩 siriactionsd 一条路，覆盖不到别的 App 的壁纸库 |

---

## 支持 / Support

- 群聊 / Community: <https://vellum.de5.net/chat>
- 问题反馈请带上 SigCheck 导出的「签名报告」与 Vellum 的「通道自检」截图

---

## 免责声明 / Disclaimer

本项目仅用于**自己设备**的个性化与调试。签名、注入、系统设置修改都可能造成设备异常，
请自行承担风险；不要用于绕过他人设备的安全机制，也不要分发任何受版权保护的内容。

For personal use on your own devices only. Signing, injection and system tweaks can break a device —
use at your own risk. Do not use it against devices you do not own.

---

## 致谢 / Credits

这个项目站在一串别人的肩膀上。下面每一条都是真正进到代码里（或作为行为依据）的上游工作：

| 上游 / Upstream | 作者 / Author | 用在哪 / Used for | 许可 |
|---|---|---|---|
| AirCard-iOS | Johnny Franks | 配对、AFC / AirTraffic 注入、PosterBoard 通道与 SwiftUI 界面基座 | MIT |
| 3105（酷卡） | 3105 作者 | `bad_query` containermanager 原语（C 实现）与行为知识 | GPL-3.0 |
| hotd0g | Simon Münch（lostfnm） | `siriactionsd` 书签解析 + PhotosFileProvider / LocalStorage 穿越的沙盒逃逸 | GPL-3.0 |
| idevice | Jackson Coxson | 设备通信 C 库 `libidevice_ffi.a` 与头文件 | MIT |
| Locus | ChrisMack32 及贡献者 | 虚拟定位会话、地图选点、路线与摇杆逻辑 | MIT |
| kexploit / 内核读写链 | opa334 | 内核直刷通道（仅 iOS 17–18.7.1、XS–16） | GPL-3.0 |
| blobswap | rooootdev | hotd0g `interruptionHandler` 与连接生命周期处理的行为依据 | — |
| Erosion | Erosion 作者 | 「调整 → Mobile」各项的行为参考，未使用其代码或资源 | 保留所有权利 |

还要谢群里那几位反复装、反复报日志的朋友：1.3.1 – 1.3.4 这几处「全新安装没有缓存就认不出容器」的问题，都是照着你们发回的自检诊断定位出来的。

Thanks to everyone who kept installing and sending back diagnostics — the container-lookup fixes
in 1.3.1–1.3.4 came straight from those reports.

各组件来源、修改说明与无担保条款另见 [`Vellum/NOTICE.md`](Vellum/NOTICE.md) 与 [`Vellum/LICENSES/`](Vellum/LICENSES/)。
