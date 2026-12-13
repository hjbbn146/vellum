# Vellum Tools

iPhone 个性化工具集，两个 App 放在一个仓库里：**Vellum**（壁纸 / 图标 / 系统调整，闭源发布）与 **SigCheck 签名查询**（完全开源）。

Two iPhone utilities in one repository: **Vellum** (wallpapers, icons, system tweaks — closed source, binary releases only) and **SigCheck** (signing inspector — fully open source).

[![Latest release](https://img.shields.io/github/v/release/hjbbn146/vellum?label=download)](https://github.com/hjbbn146/vellum/releases/latest)

---

## 下载 / Download

所有安装包都在 **Releases** 页面：[github.com/hjbbn146/vellum/releases/latest](https://github.com/hjbbn146/vellum/releases/latest)

| 文件 | 说明 | Notes |
|---|---|---|
| `Vellum-1.3.1.ipa` | 标准版，带隧道扩展，需要自己的证书/签名工具 | Full build with the tunnel extension |
| `Vellum-1.3.1-free.ipa` | 免费 Apple ID 用，已去掉扩展（免费证书签不了扩展） | Stripped build for free Apple ID signing |
| `SigCheck-1.3-unsigned.ipa` | 签名查询，未签名，自己签 | Signing inspector, unsigned |

> 两个 IPA 都是**未签名**的，必须自己签（全能签 / Sideloadly / TrollStore 等）。
> Both IPAs are **unsigned** — sign them yourself.

---

## Vellum 1.3.1

iPhone 上的「壁纸 + 图标 + 系统开关」工具。**不开源**，只发布编译好的安装包。

An iPhone tool for wallpapers, icons and system toggles. **Closed source** — binary releases only.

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
2. 用全能签 / Sideloadly 签 `Vellum-1.3.1.ipa`
3. **不要勾「修改 Bundle ID」** —— 改了之后签名身份与包名不一致，壁纸通道会被系统拒
4. 免费 Apple ID 请签 `Vellum-1.3.1-free.ipa`（免费证书签不了扩展）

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
| MCM 身份 `com.apple.mobile.MobileHouseArrest` | 有（可替代 Siri） | 只剩 siriactionsd 一条路，覆盖不到别的 App 的壁纸库 |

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
