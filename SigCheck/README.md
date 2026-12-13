# SigCheck 1.3 · 签名查询

一屏回答一个问题：**这台手机上的这个 App，到底是「谁」签的。**

iPhone 上很多东西（尤其是壁纸注入那条 XPC）不是认包名，而是认**签名身份**。
签名身份 `application-identifier` 是签名那一刻写进包里的，跟 IPA 本身无关 ——
同一份 IPA，换证书、换签名工具、装到另一台手机上，读出来可以是完全不同的值。
这个 App 把签名身份、包名、Siri / MCM 能力、以及签名里写入的全部 entitlement 摆在一屏上。

## 界面里有什么

| 区块 | 内容 |
|---|---|
| 身份 | `application-identifier`、App 包名、App ID（**点整行只复制这一个值**）、Team ID、证书类型、keychain |
| 能力 | Siri `com.apple.developer.siri`、MCM `com.apple.mobile.MobileHouseArrest`、get-task-allow、beta-reports-active |
| 签名证书权限 | 折叠展示签名里写入的**全部** entitlement，展开逐条看，可一键复制 |
| 结论 | 一句话说清这台机器为什么行 / 不行，给处置建议 |
| 报告 | 一键复制签名报告，方便两台手机对比或发给别人 |

支持中英双语，跟随系统语言。

## 它怎么读签名

- 身份 / 能力：`SecTaskCopyValueForEntitlement`，读的是**当前进程的实际签名**
- 全部权限：解析自身 Mach-O 的 `LC_CODE_SIGNATURE` → SuperBlob(`0xfade0cc0`)
  → type 5 BlobWrapper(`0xfade7171`) 里的 XML plist；支持 fat 头选 arm64 slice
- 主来源读不到时，回落到 `embedded.mobileprovision` 里的 Entitlements

不依赖任何私有符号，也不 hook 系统。

## 自己编译

工程**没有 `.xcodeproj`**，用 `swiftc` 直接编，所以不需要 Xcode 工程文件：

```bash
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun -sdk iphoneos swiftc \
  -O -whole-module-optimization \
  -target arm64-apple-ios15.0 -sdk "$SDK" -parse-as-library \
  Sources/SigCheckApp.swift Sources/ContentView.swift \
  Sources/SigningProbe.swift Sources/Lang.swift \
  -framework SwiftUI -framework UIKit -framework WebKit \
  -framework Security -framework CoreFoundation \
  -o build/SigCheck
```

打包（en.lproj 必须原样进 bundle，路径要保持 `<lang>.lproj/`）：

```bash
APP=build/Payload/SigCheck.app
mkdir -p "$APP"
cp build/SigCheck "$APP/"; chmod +x "$APP/SigCheck"
cp Info.plist "$APP/"
cp Resources/AppIcon60x60@2x.png Resources/AppIcon60x60@3x.png "$APP/"
cp -R Sources/en.lproj "$APP/"
( cd build && zip -qry SigCheck-unsigned.ipa Payload )
```

`.github/workflows/build.yml` 就是完整流水线：推上去自动产出未签名 IPA。

## 安装

未签名 IPA，自己签（全能签 / Sideloadly / TrollOS 等）。
`CFBundleIdentifier` 是 `app.caracal1588.sigcheck`，签名时**不要勾「修改 Bundle ID」**。

## License

MIT，见 [LICENSE](LICENSE)。
