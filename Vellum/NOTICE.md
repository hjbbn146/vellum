# NOTICE / 许可与归属说明

**Vellum 1.0.0** 是把 AirCard-iOS、3105（酷卡）与 Erosion 的部分能力合并、
并内置自研 LoopNIC 回环隧道的组合工程。

## 整体许可

由于工程包含 3105 的 GPL-3.0 代码（`Sources/Bridge/bad_query.c` 及其头文件），
整合后的工程整体按 **GNU General Public License v3.0** 分发。
完整许可原文见 [`LICENSES/GPL-3.0.txt`](LICENSES/GPL-3.0.txt)。

你可以再分发和修改本工程，但必须：

1. 保留本 NOTICE 与 `LICENSES/` 目录；
2. 以 GPL-3.0 公开修改后的完整源码；
3. 不额外施加限制他人行使 GPL 权利的条件。

## 组件与归属

| 组件 | 来源 | 许可 | 使用方式 |
| --- | --- | --- | --- |
| AirCard-iOS | Johnny Franks | MIT（`LICENSES/MIT-AirCard-iOS.txt`） | 配对、AFC/AirTraffic 注入、PosterBoard、Wallet、TelephonyUI，以及 SwiftUI 界面基座 |
| AirliftFFI.xcframework | AirCard-iOS 构建产物 | MIT | Rust 核心静态库，原样嵌入，未修改 |
| 3105 / 酷卡 | 3105 作者 | GPL-3.0 | 仅采用 `bad_query` containermanager 原语（C 实现）与相关行为知识 |
| hotd0g | Simon Münch（lostfnm） | GPL-3.0 | `Sources/App/Hotd0gShim.{h,m}` 原样引入（仅补注释与 NSDictionary 泛型），提供 siriactionsd 书签解析 + PhotosFileProvider / LocalStorage 穿越的沙盒逃逸 |
| Erosion | Erosion 作者 | 未开源（保留所有权利） | **未复制任何代码或资源**；“调整 → Mobile” 的五项功能按可观察行为独立实现 |
| LoopNIC | 本工程 | GPL-3.0（与本工程一致） | 自研 `NEPacketTunnelProvider` 与 IPv4 回环重写逻辑 |
| Locus | ChrisMack32 / Locus contributors | MIT（`LICENSES/MIT-Locus.txt`） | 虚拟定位会话、地图选点、路线与摇杆逻辑；接入 Vellum 自己的配对与回环隧道，不使用 LocalDevVPN |
| idevice | Jackson Coxson | MIT（`LICENSES/MIT-idevice.txt`） | `libidevice_ffi.a` 及其 C 头文件，原样嵌入，未修改 |
| Apple 系统框架 | Apple Inc. | 系统 SDK 条款 | SwiftUI、NetworkExtension、WebKit、Foundation、MapKit 等 |

AirCard 的 MIT 许可与 GPL-3.0 兼容：MIT 代码并入 GPL 组合工程后，
该部分在组合工程中按 GPL-3.0 分发，同时你仍可从上游按 MIT 获取原始 AirCard 代码。

Erosion 部分只做行为兼容：界面文案、开关顺序与写入策略均依据公开可见的
用户界面与系统行为重新编写；工程中不含 Erosion 的二进制、图片、字符串表或反编译代码。

## 修改说明（GPL-3.0 §5）

相对上游的主要修改：

- 将 AirCard 的 SwiftUI 应用与自研回环扩展合并为单一 App；
- 回环地址约定改为本机 `10.7.0.2/32`、设备 `10.7.0.1/32`，并在启动时自动连接；
- 新增按系统版本自适应的 PosterBoard 写入：iOS 27 只写旧版 descriptor 目录，
  不写 `.Posters.*` 新容器与迁移偏好；iOS 18–26 保留双写并刷新缓存；
- 新增安装账本与“只删除本 App 写入项”的移除流程；
- 新增壁纸库大图预览、卡片内操作与内嵌 WKWebView 壁纸库；
- 新增 MobileGestalt 读取、备份、事务写入与还原流程；
- 新增“调整”页与五项开关，接入 `bad_query` 沙盒扩展；
- 移植 Locus 的 DVT 虚拟定位能力，配对沿用 Vellum 的 RPPairing，传输改用 Vellum 自带的回环隧道，不依赖 LocalDevVPN；
- 重做四个标签页的原生布局，并在 iOS 26+ 使用 Liquid Glass；
- 包名、显示名称、版本号与界面文案改为 Vellum。

## 私有接口与风险

本工程使用 Apple 未公开的 MobileGestalt 键、containermanager 查询与
AirTraffic/PosterBoard 注入路径。这些接口不受 Apple 支持，可能：

- 在系统更新后失效或被主动修补；
- 触发系统不稳定、设置异常或需要恢复模式；
- 违反 Apple 开发者协议或当地法律。

请仅在你**自己拥有**的设备上、为自己研究而使用，并在操作前备份。
因使用本工程造成的设备故障、数据丢失、账号封禁或法律问题，由使用者自行承担。

## 无担保

本工程按“现状”提供，不附带任何明示或暗示的担保，包括但不限于适销性、
特定用途适用性与不侵权担保。作者与贡献者不对任何直接、间接、偶然或
后果性损害承担责任。

## 签名材料

本工程**不包含**任何证书、描述文件、Apple 账号信息或他人设备数据。
你需要使用自己的 Apple Developer 账号完成签名；Network Extension 能力
需要付费开发者账号。
