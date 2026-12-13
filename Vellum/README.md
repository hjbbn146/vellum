# Vellum 1.3.1

这个目录**不放源码**，只放说明和下载入口。

Vellum 不开源，安装包在 Releases 里：
**<https://github.com/hjbbn146/vellum/releases/latest>**

| 文件 | 说明 |
|---|---|
| `Vellum-1.3.1.ipa` | 标准版，带隧道扩展 |
| `Vellum-1.3.1-free.ipa` | 免费 Apple ID 用，已去掉扩展 |

两个都是未签名 IPA，自己签：

1. 先卸载手机上的旧版（换签名后尤其要卸）
2. 全能签 / Sideloadly 签对应那个包
3. **不要勾「修改 Bundle ID」**——签名身份和包名不一致时，壁纸那条 XPC 会被系统直接断连
4. 免费 Apple ID 只能签 `Vellum-1.3.1-free.ipa`

## 支持交互壁纸导入

- `.tendies` 壁纸包 → PosterBoard 壁纸库（锁屏直接可用）
- 静态图 → 实况照片 → 锁屏按住播放
- CarPlay 壁纸按车机尺寸裁切后替换缓存
- 导入时用「壁纸载体」（文件 App 里的一个文件夹）作伪造路径起点

装完先开「壁纸 › 壁纸通道自检」，六步全绿再导入。

## 用之前先看签名

壁纸通道的准入不是「包名对不对」，而是 `application-identifier` 与 `com.apple.developer.siri`。
导不进去时，先用 **SigCheck**（本仓库 [SigCheck/](../SigCheck)）读一遍签名，
再决定是换证书、换显式 App ID，还是换签名工具。

## 支持

群聊：<https://vellum.de5.net/chat>
