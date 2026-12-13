//
//  DepthEffectPatcher.swift
//  Vellum
//
//  fix58：壁纸页「开启景深」。
//
//  景深不是滤镜，也不是一个可以随手改的布尔开关，而是**壁纸包结构**：
//
//    versions/<N>/com.apple.posterkit.provider.instance.renderingConfiguration.plist
//        └─ 282 字节 NSKeyedArchiver 二进制 plist
//           PRPosterRenderingConfiguration.depthEffectDisabled = False
//           motionEffectsDisabled = False
//           iOS 26 / 27 上「缺这份声明」就按关处理。
//
//    versions/<N>/contents/<id>.xxx.wallpaper/Wallpaper.plist
//        └─ assets.lockAndHome.default.floatingAnimationFileNameKey
//           = "Clownfish_7400.WWDC_2022_Floating-390w-844h@3x~iphone.ca"
//
//    同目录下真的存在那个 `Clownfish_` 前缀的 .ca 浮动层目录。
//    再配上 Background / Foreground 两层，系统才会把前景抠像叠在时间前面。
//
//  所以「开启景深」= 导入前给临时解压目录补齐这几样东西。
//  ⚠️ 只改 tempStageDir 里的临时副本：用户导入的原始 .tendies 一个字节都不动，
//     配对路径、注入落点、ID 改写规则也全部不动。
//

import Foundation

enum DepthEffectPatcher {

    /// 壁纸页开关的持久化键（TendiesView 用 @AppStorage 读写）。
    static let enabledKey = "vellum.tendies.depthEffect"

    /// ⚠️ fix64：**不能**直接写 `UserDefaults.standard.bool(forKey:)`。
    ///
    /// 那个 API 在「键不存在」时返回 `false`，而界面层用的是
    /// `@AppStorage(...) = true` —— 它只是「读不到时返回 true」，**不会**
    /// 往 UserDefaults 里落值。两边语义不一致 ⇒ 全新安装的机器：
    /// 界面显示景深是「开」的，`isEnabled` 却是 `false`，于是
    /// `patch()` 在第一行 `guard isEnabled else { return }` 就返回了，
    /// 那份同时带 `depthEffectDisabled=False` 与 `motionEffectsDisabled=False`
    /// 的 282B 声明**一个字节都没写**。
    ///
    /// 表现就是用户看到的两件事：景深没反应、交互式（动效）壁纸变静态。
    /// 所以这里按「没设过 = 开」取值，与界面默认保持一致。
    static var isEnabled: Bool {
        if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: enabledKey)
    }

    static let renderingPlistName =
        "com.apple.posterkit.provider.instance.renderingConfiguration.plist"

    static let renderingPlistLength = 282

    /// 从官方有景深样本里逐字节取出的 282 字节声明。
    /// ⚠️ **绝不用 plist 库重新生成**：NSKeyedArchiver 的 UID 引用结构一变，
    ///    系统就读不出来，表现是「文件在，景深还是关的」。
    ///    本地三份样本（林初雪.tendies / tendies-depth.zip / GyroDepths）全部
    ///    是同一份字节，sha256 前 12 位 = 44c5d528c791。
    private static let renderingPlistBase64 = [
        "YnBsaXN0MDDUAQIDBAUGFBdZJGFyY2hpdmVyWCRvYmplY3RzVCR0b3BYJHZlcnNpb25fEA9OU0tl",
        "eWVkQXJjaGl2ZXKjBwgOVSRudWxs0wkKCwwNDVYkY2xhc3NfEBNkZXB0aEVmZmVjdERpc2FibGVk",
        "XxAVbW90aW9uRWZmZWN0c0Rpc2FibGVkgAII0g8QERJYJGNsYXNzZXNaJGNsYXNzbmFtZaISE18Q",
        "HlBSUG9zdGVyUmVuZGVyaW5nQ29uZmlndXJhdGlvblhOU09iamVjdNEVFlRyb290gAESAAGGoAgR",
        "GyQpMkRITlVccoqMjZKbpqnK09bb3QAAAAAAAAEBAAAAAAAAABgAAAAAAAAAAAAAAAAAAADi",
    ].joined()

    private static var renderingPlistBytes: Data? {
        guard let data = Data(base64Encoded: renderingPlistBase64),
              data.count == renderingPlistLength else { return nil }
        return data
    }

    // MARK: - Result

    private struct Outcome {
        var declarationsWritten = 0
        var declarationsAlready = 0
        var floatingRenamed = 0
        var floatingAlready = 0
        var floatingSeen = 0
        var wallpaperPlists = 0
        var bundlesWithoutFloating = 0
        /// fix64：只读诊断 —— 包自己声明了「要设备动效」的份数（`wantsDeviceMotion`）。
        /// 这是「交互式壁纸」在系统里的开关，但**本 App 从不写它**：
        /// 写错会把纯静态包也标成动效，PosterBoard 渲染不出来就是黑屏。
        /// 所以这里只统计、不上报为失败，只用于给用户一句人话解释。
        var motionClaimed = 0
        var motionMissing = 0
        var failures: [String] = []

        mutating func absorb(_ other: Outcome) {
            declarationsWritten += other.declarationsWritten
            declarationsAlready += other.declarationsAlready
            floatingRenamed += other.floatingRenamed
            floatingAlready += other.floatingAlready
            floatingSeen += other.floatingSeen
            wallpaperPlists += other.wallpaperPlists
            bundlesWithoutFloating += other.bundlesWithoutFloating
            motionClaimed += other.motionClaimed
            motionMissing += other.motionMissing
            failures.append(contentsOf: other.failures)
        }
    }

    // MARK: - Entry

    /// 对这一批描述符补齐景深结构。开关关掉时**整个函数直接返回**，
    /// 保证「不改别处」—— 关闭状态下导入链路与 fix57 逐字节一致。
    static func patch(descriptors: [URL], log: (String) -> Void) {
        guard isEnabled else { return }
        guard let bytes = renderingPlistBytes else {
            log("  ❌ 景深：内嵌的 282 字节声明常量损坏，已跳过（不影响壁纸导入）。")
            DiagLog.append("depth: rendering plist constant invalid")
            return
        }
        guard !descriptors.isEmpty else { return }

        var total = Outcome()
        for url in descriptors {
            total.absorb(patchOne(descriptorURL: url, bytes: bytes))
        }

        log("  🫧 景深：\(descriptors.count) 个描述符 · 声明补 \(total.declarationsWritten) 处"
            + "（本来就有 \(total.declarationsAlready)）· 浮动层加前缀 \(total.floatingRenamed) 处"
            + "（本来就有 \(total.floatingAlready)）")
        if total.bundlesWithoutFloating > 0 {
            log("     ⚠️ \(total.bundlesWithoutFloating) 份 Wallpaper.plist 里没有 Floating 层"
                + "（动感 / 陀螺 / ParameterizedCA 包），只能补 282B 声明；"
                + "这类包没有浮动层，强开景深可能不生效，也可能挡住锁屏时间。")
        }
        // fix64：把「这张包到底是不是交互式」讲清楚。
        // 静态包 + 交互式包在导入链路上**完全一样**，差别只在这两个计数上，
        // 用户看到「没动效」时不用再猜是写失败还是包本身没有。
        if total.wallpaperPlists > 0 {
            log("     🌀 动效声明：\(total.motionClaimed) 份包自带 wantsDeviceMotion=true，"
                + "\(total.motionMissing) 份没有（没有的那些导入后就是静态壁纸，"
                + "不是写入失败）。")
        }
        for line in total.failures.prefix(3) {
            log("     ⚠️ 景深：\(line)")
        }
        DiagLog.append(
            "depth: descriptors=\(descriptors.count) decl=\(total.declarationsWritten)"
            + " already=\(total.declarationsAlready) renamed=\(total.floatingRenamed)"
            + " noFloating=\(total.bundlesWithoutFloating) plists=\(total.wallpaperPlists)"
            + " failures=\(total.failures.count)"
        )
    }

    // MARK: - One descriptor

    private static func patchOne(descriptorURL: URL, bytes: Data) -> Outcome {
        let fm = FileManager.default
        var out = Outcome()

        // 1) 找出这个描述符里所有 Wallpaper.plist。
        //    不硬拼 `versions/N/contents/*.wallpaper/`：深路径 Container/ 包、
        //    根级扁平 descriptors/ 包、以及只有 versions/0 的 Gyro 包长得都不一样。
        var plistURLs: [URL] = []
        if let enumerator = fm.enumerator(
            at: descriptorURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            while let itemURL = enumerator.nextObject() as? URL {
                let lower = itemURL.path.lowercased()
                if lower.contains("__macosx") || lower.contains("/._") { continue }
                if itemURL.lastPathComponent == "Wallpaper.plist" { plistURLs.append(itemURL) }
            }
        }
        out.wallpaperPlists = plistURLs.count

        // 2) 改 Wallpaper.plist：给浮动层键和目录都加 `Clownfish_` 前缀。
        //    这是「有 Floating 层但没开景深」的包（CAPlayground 导出的无景深
        //    LayeredAnimation 就是这种）与「有景深」的包之间唯一的结构差别。
        for plistURL in plistURLs {
            noteMotionClaim(at: plistURL, outcome: &out)
            patchWallpaperPlist(at: plistURL, outcome: &out)
        }

        // 3) 往每个版本目录写 282B 声明。
        //    版本目录优先从 Wallpaper.plist 的位置反推，再补上实际存在的
        //    versions/* 目录；一个都找不到时退回描述符根（引用卡形态）。
        var versionDirs: [URL] = []
        var seen = Set<String>()
        for plistURL in plistURLs {
            if let dir = versionDirectory(for: plistURL), seen.insert(dir.path).inserted {
                versionDirs.append(dir)
            }
        }
        let versionsRoot = descriptorURL.appendingPathComponent("versions", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(
            at: versionsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue,
                      seen.insert(entry.path).inserted else { continue }
                versionDirs.append(entry)
            }
        }
        if versionDirs.isEmpty { versionDirs.append(descriptorURL) }

        for dir in versionDirs {
            let dest = dir.appendingPathComponent(renderingPlistName)
            if let existing = try? Data(contentsOf: dest), existing == bytes {
                out.declarationsAlready += 1
                continue
            }
            do {
                try bytes.write(to: dest, options: .atomic)
                out.declarationsWritten += 1
            } catch {
                out.failures.append("写声明失败 \(dir.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return out
    }

    /// `.../versions/1/contents/x.wallpaper/Wallpaper.plist` → `.../versions/1`
    private static func versionDirectory(for plistURL: URL) -> URL? {
        var current = plistURL.deletingLastPathComponent()
        for _ in 0..<8 {
            let parent = current.deletingLastPathComponent()
            if parent.lastPathComponent == "versions" { return current }
            if parent.path == current.path { return nil }
            current = parent
        }
        return nil
    }

    // MARK: - Wallpaper.plist

    /// fix64：只读 —— 记一下这份包有没有声明 `wantsDeviceMotion`。
    ///
    /// 刻意独立于 `patchWallpaperPlist`：那个函数开头就 `guard ... assets as? [String: Any]`，
    /// 没有 `assets` 的包会直接返回，统计会漏。这里单独读一遍，不写任何键。
    private static func noteMotionClaim(at url: URL, outcome: inout Outcome) {
        guard let data = try? Data(contentsOf: url),
              let root = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any] else { return }
        if (root["wantsDeviceMotion"] as? Bool) == true {
            outcome.motionClaimed += 1
        } else {
            outcome.motionMissing += 1
        }
    }

    private static func patchWallpaperPlist(at url: URL, outcome: inout Outcome) {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: url),
              var root = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any],
              var assets = root["assets"] as? [String: Any] else {
            outcome.failures.append("读不出 Wallpaper.plist：\(url.lastPathComponent)")
            return
        }

        let before = outcome.floatingSeen
        let bundleDir = url.deletingLastPathComponent()
        let changed = patchFloating(in: &assets, bundleDir: bundleDir, outcome: &outcome)
        if outcome.floatingSeen == before {
            outcome.bundlesWithoutFloating += 1
        }

        guard changed else { return }
        root["assets"] = assets
        do {
            let updated = try PropertyListSerialization.data(
                fromPropertyList: root, format: .binary, options: 0)
            try updated.write(to: url, options: .atomic)
        } catch {
            outcome.failures.append("写回 Wallpaper.plist 失败：\(error.localizedDescription)")
        }
    }

    /// 递归找 `floatingAnimationFileNameKey` / `floatingAnimationFileName`，
    /// 值不带 `Clownfish_` 前缀时：目录改名 + 键值同步改，两者必须成对。
    /// 递归而不是写死 `assets.lockAndHome.default` —— 不同包的层级深浅不一样。
    private static func patchFloating(
        in dict: inout [String: Any],
        bundleDir: URL,
        outcome: inout Outcome
    ) -> Bool {
        var changed = false

        let key = ["floatingAnimationFileNameKey", "floatingAnimationFileName"]
            .first { dict[$0] is String }
        if let keyName = key, let raw = dict[keyName] as? String, !raw.isEmpty {
            outcome.floatingSeen += 1
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if trimmed.hasPrefix("Clownfish_") {
                outcome.floatingAlready += 1
            } else {
                let newName = "Clownfish_" + trimmed
                let oldDir = bundleDir.appendingPathComponent(trimmed, isDirectory: true)
                let newDir = bundleDir.appendingPathComponent(newName, isDirectory: true)
                if fmIsDirectory(newDir.path) {
                    // 之前已经改过名（重复执行 / 双根副本），只把 plist 键对齐。
                    outcome.floatingAlready += 1
                } else if fmIsDirectory(oldDir.path) {
                    do {
                        try FileManager.default.moveItem(at: oldDir, to: newDir)
                        outcome.floatingRenamed += 1
                    } catch {
                        outcome.failures.append("浮动层改名失败 \(trimmed)：\(error.localizedDescription)")
                    }
                } else {
                    // 目录不在包里（引用卡 / 资源外置）。键值先对齐，
                    // 但不假装景深已经生效 —— 日志里说清楚。
                    outcome.failures.append("浮动层目录不存在：\(trimmed)")
                }
                dict[keyName] = newName
                changed = true
            }
        }

        // 先拷一份 key 列表，避免遍历过程中改字典触发 CoW / 重叠访问。
        let keys = Array(dict.keys)
        for k in keys {
            guard var child = dict[k] as? [String: Any] else { continue }
            if patchFloating(in: &child, bundleDir: bundleDir, outcome: &outcome) {
                dict[k] = child
                changed = true
            }
        }
        return changed
    }

    private static func fmIsDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}
