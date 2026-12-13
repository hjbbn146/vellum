//
//  WallpaperInjection.swift
//  Vellum
//
//  Version-aware wallpaper installation.
//
//  iOS 18–26 accepts descriptors in both the legacy extension folders and the
//  newer .Posters.* containers. iOS 27 does not: writing the new containers or
//  the migration preferences makes PosterBoard hide the wallpaper gallery.
//  The planner therefore keeps iOS 27 on the legacy write path and uses the
//  direct container writer whenever the local container grant is available.
//

import Foundation
// build291：写权限复核要用 POSIX access(2)（R_OK / W_OK）。
import Darwin

// MARK: - Method

enum WallpaperInjectionMethod: String, CaseIterable, Identifiable, Codable {
    case automatic
    case compatibility
    case standard
    /// 恢复刷：内置空白库，快（约 10–20 秒），**会替换原有壁纸**。
    case builtinRestore
    /// 恢复刷：先拉设备真实壁纸库再写回，慢（几分钟），**保留原有壁纸**。
    case fullRestore

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "自动模式"
        case .compatibility: return "兼容模式"
        case .standard: return "完整模式"
        case .builtinRestore: return "内置库导入"
        case .fullRestore: return "完整备份导入"
        }
    }

    /// 选中这个方式**需要准备什么** —— 给用户一眼看懂的一句话。
    ///
    /// ★ 2026-11-26 老板要求：把原来那行技术小字（"只写入旧版 descriptor 目录、
    ///   不修改缓存偏好、隧道不可用时自动改用本机直写"）换掉，改成
    ///   「这个模式需不需要配对文件 / 回环隧道」这种能直接照做的话。
    var detail: String {
        switch self {
        case .automatic:
            return "自动挑一种能用的写法。不需要配对文件，也不用连回环隧道。"
        case .compatibility:
            return "直接写入，不需要配对文件，也不用连回环隧道。"
        case .standard:
            return "直接写入并刷新缓存，不需要配对文件。iOS 27 起缓存靠重启 PosterBoard 刷新（不再写迁移偏好）。"
        case .builtinRestore:
            return "需要先导入配对文件、再连上回环隧道（缺一样都刷不进去）。约 10–20 秒，刷完要重启。"
        case .fullRestore:
            return "需要配对文件 + 回环隧道，耗时几分钟。刷完手机会走一遍设置流程（设备本身行为）。"
        }
    }

    /// 这个方式需不需要「配对文件 + 回环隧道」这两样前置条件。
    /// 界面据此显示需求提示（绿色=不需要，橙色=需要）。
    var requiresPairingAndTunnel: Bool { isRestoreBased }

    /// 这两种都要走恢复刷页面（不是直刷）。
    var isRestoreBased: Bool {
        self == .builtinRestore || self == .fullRestore
    }

    /// 界面上**可选**的写入方式。
    ///
    /// ★ 2026-11-26 先下线过一轮（老板要求隐藏），当天按 Drift 的写法修好后重新开放：
    ///   完整备份包的整机语义不再被强行改写成稀疏包，见 `RestoreService.writeBack(sparse:)`。
    ///   现在两种模式都在，列表顺序不变。
    static var selectable: [WallpaperInjectionMethod] {
        // build236（老板 2026-12-01）：自动模式与完整模式表现一致 → 合并成一个，
        // 列表只留「兼容 / 完整 / 内置库 / 完整备份」四项。
        // automatic 仍保留在枚举里只为兼容旧存档（解码不会失败），界面上不再出现。
        [.compatibility, .standard, .builtinRestore, .fullRestore]
    }

    /// 状态卡上用的短标签。
    ///
    /// ★ 2026-11-26 真机反馈：切到「壁纸库导入」后状态卡仍显示「兼容写入」，
    ///   看起来像没切过去。根因是 `badge` 只看 `route`，而 restore 两种
    ///   给的是 `.directLegacy` → 永远 `isCompatibilityMode == true`。
    ///   这里单独给它们一个标签，别再被 route 推导覆盖。
    var shortBadge: String {
        switch self {
        case .automatic: return "自动"
        case .compatibility: return "兼容写入"
        case .standard: return "完整写入"
        case .builtinRestore: return "内置库导入"
        case .fullRestore: return "完整备份导入"
        }
    }
}

// MARK: - Plan

enum WallpaperWriteRoute: String {
    case directLegacy
    case tunnelLegacy
    case tunnelDual
}

struct WallpaperInjectionPlan {
    let systemMajor: Int
    let method: WallpaperInjectionMethod
    let route: WallpaperWriteRoute
    let generation: Int
    let writesPreferences: Bool
    /// fix42：已经通过隧道请求过重启桌面（Diagnostics Relay），rc=0。
    /// 为 true 时说明 PosterBoard 应该已经重新扫过库；界面可以据此少走 NeoSpring。
    var respringDone: Bool = false
    /// fix44：这一轮真被确认落盘的壁纸条数（0 = 一张都没进去，界面别报成功）。
    var confirmedCount: Int = 0

    /// 恢复刷两种模式不算「兼容写入」——它们走的是恢复通道，
    /// 跟 descriptor 直刷是两条完全不同的路。
    var isRestoreMode: Bool { method.isRestoreBased }

    var isCompatibilityMode: Bool {
        if method.isRestoreBased { return false }
        // build250：完整模式在 iOS 27 上和兼容模式同一写入形状，
        // 但用户选的是「完整模式」，界面就不能回头显示「兼容写入」（那是误报）。
        if method == .standard { return false }
        return route != .tunnelDual
    }

    var badge: String {
        if method.isRestoreBased {
            return "iOS \(systemMajor) · \(method.shortBadge)"
        }
        return "iOS \(systemMajor) · " + (isCompatibilityMode ? "兼容写入" : "完整写入")
    }

    var summary: String {
        if method.isRestoreBased {
            return method.detail
        }
        if method == .standard && !writesPreferences {
            return "写入旧版 descriptor 目录，写完后重启 PosterBoard 刷新（iOS 27 起不再写迁移偏好，避免合集被整片隐藏）。"
        }
        switch route {
        case .directLegacy:
            return "本机直接写入旧版 descriptor 目录，不修改缓存偏好。"
        case .tunnelLegacy:
            return "写入旧版 descriptor 目录，不修改缓存偏好；隧道不可用时自动改用本机直写。"
        case .tunnelDual:
            return "写入新旧两套容器并刷新 PosterBoard 缓存；隧道不可用时自动改用本机直写。"
        }
    }
}

// MARK: - 通道策略（fix55）

/// 「要不要用回环隧道」的全局开关。
///
/// 背景：iOS 27.2 上回环隧道那条路只剩 AirTraffic，而 AirTraffic 是
/// 「协议层 rc=0 但文件不落盘」—— 看着像成功了，实际一张都没进去，
/// 还会把「新漏洞到底成不成」这件事彻底盖住。
///
/// 所以在 27.2 及以上**默认停用隧道**：导不进去就直接说清楚为什么，
/// 别偷偷换一条注定失败的路。老系统（<= 27.1）照旧，隧道该用就用。
enum WallpaperChannelPreference {
    private static let key = "vellum.wallpaper.localOnly"

    /// 按系统版本算出来的默认值：27.2 及以上「只用本机」。
    static var defaultLocalOnly: Bool {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        if version.majorVersion > 27 { return true }
        if version.majorVersion < 27 { return false }
        return version.minorVersion >= 2
    }

    /// 用户没设过就按版本默认值；设过以用户为准。
    ///
    /// ⚠️ fix64：**27.2 及以上一律只用本机**，忽略用户以前的手动设置。
    /// 原因：27.2 起 class-13 的 partDomain ".." 校验被补上，回环隧道这条老路
    /// 已经走不通；再放它进来只会在导入时弹「本机没找到壁纸库 / 回环隧道已停用」
    /// 把整条流程打断。老板的要求是：27.2 不该走回环隧道。
    static var localOnly: Bool {
        get {
            if defaultLocalOnly { return true }
            if let stored = UserDefaults.standard.object(forKey: key) as? Bool {
                return stored
            }
            return defaultLocalOnly
        }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// 清掉手动设置，回到按版本判定。
    static func resetToDefault() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    // MARK: - build254 · 旧沙盒逃逸停用开关

    /// ★ 老板 2026-12-12：「把兼容模式和完整模式里面的那些沙盒逃逸漏洞先禁用掉，
    /// 不是删除，只是禁用掉，然后用这个最新的沙盒逃逸漏洞（hotd0g）」。
    ///
    /// ★ build292（老板 2026-12-13）：「现在不再限制那些通道了，但优先最新的
    ///   hotd0g，然后按顺序排，QW 漏洞这些放进去。」
    ///
    /// 所以默认改成 **false（不限制）**：hotd0g 永远排第 1，旧通道
    /// （WorseQuery / class-13 / 付费证书 / 回环 / AirTraffic / 内核链）
    /// 按设备规则排在后面，兼容模式失败即自动切下一条。
    ///
    /// 旧版（build254–291）默认是 true，会把队列锁成只用 hotd0g 一条。
    /// 已经装过旧版的机器，UserDefaults 里可能留着 true —— 这里做一次性迁移
    /// 把它清掉，让老用户也回到「不限制」；之后用户自己拨开关仍然有效。
    private static let legacyKey = "vellum.wallpaper.legacyEscapesDisabled"
    private static let legacyMigratedKey = "vellum.wallpaper.channelAll.v2"

    static var legacyEscapesDisabled: Bool {
        get {
            let defaults = UserDefaults.standard
            if !defaults.bool(forKey: legacyMigratedKey) {
                // 一次性迁移：旧版写进去的「禁用」不带到新版本。
                defaults.removeObject(forKey: legacyKey)
                defaults.set(true, forKey: legacyMigratedKey)
            }
            if let stored = defaults.object(forKey: legacyKey) as? Bool {
                return stored
            }
            return false
        }
        set { UserDefaults.standard.set(newValue, forKey: legacyKey) }
    }

    static var legacyIsDefault: Bool {
        UserDefaults.standard.object(forKey: legacyKey) == nil
    }

    static func resetLegacyToDefault() {
        UserDefaults.standard.removeObject(forKey: legacyKey)
    }

    // MARK: - build256 · hotd0g 连不上时的自动兜底

    /// 真机上 hotd0g 连 siriactionsd 拿到 `NSCocoaErrorDomain 4097`（服务被立刻断开）。
    /// 这时候如果还死守「只跑 hotd0g」，用户就一张壁纸都导入不了。
    /// 所以连不上会留一条带时间戳的记录，`orderedChannels()` 看到它就把旧通道
    /// **临时**放回队列（hotd0g 仍排第 1）—— 不改用户那个开关的值。
    private static let hotd0gFailKey = "vellum.wallpaper.hotd0gConnectFailedAt"

    /// 多久以内算「这台机器上连不上」。过期就再给 hotd0g 一次机会。
    private static let hotd0gFailWindow: TimeInterval = 7 * 24 * 3600

    static func markHotd0gConnectFailed() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: hotd0gFailKey)
    }

    static func clearHotd0gConnectFailed() {
        UserDefaults.standard.removeObject(forKey: hotd0gFailKey)
    }

    static var hotd0gConnectFailed: Bool {
        let stamp = UserDefaults.standard.double(forKey: hotd0gFailKey)
        guard stamp > 0 else { return false }
        return Date().timeIntervalSince1970 - stamp < hotd0gFailWindow
    }

    /// 连不上的时间，给界面显示用。
    static var hotd0gConnectFailedText: String {
        let stamp = UserDefaults.standard.double(forKey: hotd0gFailKey)
        guard stamp > 0 else { return "" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: stamp))
    }
}

enum WallpaperInjectionPlanner {
    static var systemMajor: Int {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    }
    static func plan(
        method: WallpaperInjectionMethod,
        systemMajor: Int = WallpaperInjectionPlanner.systemMajor,
        generationHint: Int? = nil
    ) -> WallpaperInjectionPlan {
        let generation = generationHint ?? defaultGeneration(for: systemMajor)

        switch method {
        case .automatic:
            if systemMajor >= 27 {
                return WallpaperInjectionPlan(
                    systemMajor: systemMajor,
                    method: method,
                    route: .directLegacy,
                    generation: generation,
                    writesPreferences: false
                )
            }
            if systemMajor >= 18 {
                return WallpaperInjectionPlan(
                    systemMajor: systemMajor,
                    method: method,
                    route: .tunnelDual,
                    generation: generation,
                    writesPreferences: true
                )
            }
            return WallpaperInjectionPlan(
                systemMajor: systemMajor,
                method: method,
                route: .tunnelLegacy,
                generation: generation,
                writesPreferences: false
            )

        case .compatibility:
            return WallpaperInjectionPlan(
                systemMajor: systemMajor,
                method: method,
                route: .tunnelLegacy,
                generation: generation,
                writesPreferences: false
            )

        case .standard:
            // ★ build250（老板 2026-12-05）：iOS 27 起**不写**迁移偏好 ——
            //   写进去 PosterBoard 会把「合集」整片隐藏（本文件开头就有这条结论），
            //   而且那一步的写盘失败会把整条通道判成失败（完整模式 10 条全挂的根因）。
            //   27+ 的完整模式因此与兼容模式同一写入形状，额外动作只有「重启 PosterBoard 刷新」。
            let dual = systemMajor >= 18 && systemMajor < 27
            return WallpaperInjectionPlan(
                systemMajor: systemMajor,
                method: method,
                route: dual ? .tunnelDual : .tunnelLegacy,
                generation: generation,
                writesPreferences: dual
            )

        case .builtinRestore, .fullRestore:
            // 这两种不走直刷：真正的工作在「内置库导入」页面里做（恢复通道）。
            // 这里给一个不会被执行到的占位 plan，保证已有的 plan/摘要 UI 不崩。
            return WallpaperInjectionPlan(
                systemMajor: systemMajor,
                method: method,
                route: .directLegacy,
                generation: generation,
                writesPreferences: false
            )
        }
    }

    static func defaultGeneration(for systemMajor: Int) -> Int {
        systemMajor <= 16 ? 59 : 61
    }

    static func legacyExtension(for extensionID: String) -> String {
        switch extensionID {
        case "com.apple.Posters.CollectionsPosterApp":
            return "com.apple.WallpaperKit.CollectionsPoster"
        case "com.apple.Posters.MercuryPosterApp":
            return "com.apple.MercuryPoster"
        default:
            // iOS 26+ 的扩展 ID 带 "Posters." 段和 "App" 后缀，旧系统用短名。
            // 例如 com.apple.Posters.WeatherPosterApp.WeatherPoster
            //   -> com.apple.WeatherPoster.WeatherPoster
            return shortenPosterExtension(extensionID)
        }
    }

    static func modernExtension(for legacyExtension: String) -> String? {
        switch legacyExtension {
        case "com.apple.WallpaperKit.CollectionsPoster":
            return "com.apple.Posters.CollectionsPosterApp"
        case "com.apple.MercuryPoster":
            return "com.apple.Posters.MercuryPosterApp"
        default:
            // com.apple.WeatherPoster.WeatherPoster
            //   -> com.apple.Posters.WeatherPosterApp.WeatherPoster
            return expandPosterExtension(legacyExtension)
        }
    }

    /// `shortenPosterExtension` 的反向操作。
    /// 只处理 `<X>Poster.<Y>` 这种 Poster 扩展名；
    /// `com.apple.PhotosUIPrivate.PhotosPosterProvider` 之类不在此列，返回 nil。
    static func expandPosterExtension(_ legacy: String) -> String? {
        let prefix = "com.apple."
        guard legacy.hasPrefix(prefix),
              !legacy.hasPrefix("com.apple.Posters.") else { return nil }

        let body = String(legacy.dropFirst(prefix.count))
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].hasSuffix("Poster") else { return nil }
        return "com.apple.Posters.\(parts[0])App.\(parts[1])"
    }

    /// 把带 `Posters.` 段的新式扩展 ID 压成旧系统使用的短名。
    /// 已经是短名、或不符合这个模式的，原样返回。
    static func shortenPosterExtension(_ extensionID: String) -> String {
        let prefix = "com.apple.Posters."
        guard extensionID.hasPrefix(prefix) else { return extensionID }

        var body = String(extensionID.dropFirst(prefix.count))
        // UnityPosterApp.Unity2025Poster -> UnityPoster.Unity2025Poster
        body = body.replacingOccurrences(of: "App.", with: ".")
        // CollectionsPosterApp -> CollectionsPoster
        if body.hasSuffix("App") {
            body = String(body.dropLast(3))
        }
        guard !body.isEmpty else { return extensionID }
        return "com.apple." + body
    }
}

// MARK: - Direct container writer

enum DirectWallpaperStore {
    private static let storeRelativePath = "Library/Application Support/PRBPosterExtensionDataStore"
    private static var grantedContainers: Set<String> = []
    private static let lock = NSLock()

    /// PosterBoard 的 system-group 容器在所有设备上是同一个固定路径。
    /// 有了它就能跳过「隧道查容器」这一步，直接靠沙盒扩展写盘。
    static let defaultContainerPath =
        "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.PosterBoard"

    /// ⚠️ fix20 更正 + fix21 再更正（真机取证）：
    /// 以前这里写的是「`PRBPosterExtensionDataStore` 永远在 SystemGroup 容器里，
    /// app-data 容器（`/var/mobile/Containers/Data/Application/<UUID>`）写了没用」。
    /// **方向是反的**：同一份日志里两份容器的目录结构对比——
    ///
    /// | | PosterBoard 的 **app-data 容器** | **SystemGroup 容器** |
    /// |---|---|---|
    /// | `<gen>/` 下 | `Extensions/`、`GalleryCache/`、**`PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3`(+shm/wal)**、`PRPosterRoleLockScreen-gallery-index.json`、`-switcher-index.json` | 只有 `Extensions/` |
    /// | 扩展目录下 | `ProviderInfo.plist`、`configurations/`、`descriptors/`、**`staticdescriptors/`**、**`suggestionDescriptors/`** | 只有 `descriptors/` |
    /// | 内容 | 系统内置 16 张渐变 + 6 张 NanoUniverse + 3105 装的条目 | 只有写进去的那几张 |
    ///
    /// 所以系统在服务的是 **app-data 容器**那一份（带 SQLite 与画廊索引），
    /// 写进 SystemGroup 一定看不见 —— fix13/15 的那几次 `apply: container=/private/var/containers/Shared/SystemGroup/...`
    /// 就是这个下场。
    /// **但 fix21 必须说清楚：选对容器只是必要条件，不是充分条件。**
    /// fix16 的日志 `apply: container=/var/mobile/Containers/Data/Application/92EFEF4E…`
    /// 已经写在 app-data 里、`store[after] n=2` 也看得见我们那条，卡片照样不出现；
    /// 同一条日志里 3105 的 `7297B677#95420`（同一个 WWDC_2022 包）是显示的。
    /// 两者的结构差异只剩 `versions/1/scratch/SnapshotCache.cachedb/`（系统渲染后落的快照），
    /// 也就是说「文件写进去了」和「系统把它登记进 SQLite/画廊索引」还差一环。
    /// 配对/隧道看起来必需，只是因为 `al_find_app_container` 恰好是唯一
    /// 能拿到那个 app-data 路径的手段（fix19 有配对时 `route=directLegacy`，
    /// 写的仍是本机直写）—— 现在改用 `PosterBoardContainer` 免配对拿路径。
    static let systemGroupMarker = "systemgroup.com.apple.PosterBoard"

    static func isPosterBoardStoreContainer(_ containerPath: String) -> Bool {
        let trimmed = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // 这里只问「这是不是 PosterBoard 的容器」，两种都算；
        // 到底能不能生效由 `storeKind(at:)` 判，别再靠路径字符串猜。
        return trimmed.contains(systemGroupMarker)
            || trimmed.contains("/Containers/Data/Application/")
    }

    /// 收敛路径写法（`/var/...` 与 `/private/var/...` 是同一个地方）。
    static func canonicalContainer(_ containerPath: String) -> String {
        let trimmed = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultContainerPath }
        return trimmed
    }

    // MARK: - 壁纸库是「活的」还是「镜像」（fix20 的判据）

    enum PosterStoreKind: Sendable {
        case none
        case mirrorOnly
        case live
    }

    /// 只看目录结构判断这个容器里的壁纸库是哪一种（调用前要先拿到访问权限）。
    /// live = 有 SQLite / GalleryCache / 画廊索引 / suggestionDescriptors 里的任意一种；
    /// mirrorOnly = 只有 `Extensions/<ext>/descriptors/`，系统不会读。
    static func storeKind(at containerPath: String) -> PosterStoreKind {
        let fm = FileManager.default
        let store = storeURL(containerPath: containerPath)
        // ★ build290：先看 store 根本身。新系统可能把 SQLite 直接放在根上、
        //   或把 generation 那一层并掉 —— 旧判据「必须能列出数字 gen 目录」
        //   会一票否决整台机器（权限明明拿到了，却报「没有壁纸库」）。
        let top = (try? fm.contentsOfDirectory(atPath: store.path)) ?? []
        if top.contains(where: { $0.contains("PosterExtensionDataStore") }) { return .live }
        guard let generations = try? fm.contentsOfDirectory(
            at: store, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ), !generations.isEmpty else { return top.isEmpty ? .none : .mirrorOnly }

        var sawExtensions = false
        var numericGenerations = 0
        for generationURL in generations {
            guard Int(generationURL.lastPathComponent) != nil else { continue }
            numericGenerations += 1
            let entries = (try? fm.contentsOfDirectory(atPath: generationURL.path)) ?? []
            if entries.contains(where: { $0.contains("PosterExtensionDataStore") && $0.contains("sqlite") })
                || entries.contains("GalleryCache")
                || entries.contains(where: { $0.hasSuffix("-gallery-index.json") })
                || entries.contains(where: { $0.hasSuffix("-switcher-index.json") }) {
                return .live
            }
            if entries.contains("Extensions") { sawExtensions = true }
            // 画廊/静态描述符也可能只挂在扩展目录上，同样算活。
            let extRoot = generationURL.appendingPathComponent("Extensions", isDirectory: true)
            if let exts = try? fm.contentsOfDirectory(
                at: extRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) {
                for ext in exts {
                    for marker in ["suggestionDescriptors", "staticdescriptors", "configurations"]
                    where fm.fileExists(atPath: ext.appendingPathComponent(marker, isDirectory: true).path) {
                        return .live
                    }
                }
            }
        }
        // ★ build290：只认出数字 generation、认不出具体索引文件的，不再当「没有库」。
        //   判据从「我认识这些文件名」退到「结构像壁纸库」，先把路径交出去，
        //   写不写得进由写入探针说话。
        if sawExtensions || numericGenerations > 0 { return .mirrorOnly }
        return .none
    }

    /// 探测当前进程能否在本机直写这个容器（不写任何文件）。
    /// 只要 `bad_query` 拿不到沙盒扩展就返回 false，调用方应当回退到隧道。
    /// ⚠️ 只问「拿不拿得到权限」，**不判**库是不是活的 —— 那是 `diagnose` 的事。
    /// 这里保持轻量：`PosterBoardContainer` 枚举候选时会逐个调它。
    static func canWriteInPlace(containerPath: String) -> Bool {
        let trimmed = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // ⭐ fix56：先对容器根建租约，再看**映射后的** store 路径在不在。
        //   旧版是先算 store 路径再要权限，class-7 拿到的是链接路径，
        //   用真实路径去 fileExists 永远是 false —— 于是每个候选都被判死。
        guard grantAccess(to: trimmed) else { return false }
        let store = storeURL(containerPath: trimmed)
        return FileManager.default.fileExists(atPath: store.path)
    }

    /// ★ build278：自检专用 —— **真的**往壁纸库里写一个几十字节的探针文件再删掉。
    ///
    /// 为什么必须有：`Hotd0g.grant` 报 ok 只说明「daemon 回了一个 wrapper / 目标能 open」，
    /// 不等于「这个进程写得动这个目录」。extension 可能只给了读权限、
    /// 或者拿到的是父目录的扩展而对子目录不递归 —— 这两种情况在自检里
    /// 全都显示「可读写」，一导入就失败。写一次再读回来是唯一不含糊的判据。
    ///
    /// 只读 + 立刻删除，不碰任何系统文件；失败也只是自检里多一行红字。
    static func probeWrite(containerPath: String) -> String {
        let trimmed = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "失败：容器路径为空" }
        guard grantAccess(to: trimmed) else {
            let why = lastFailure.isEmpty ? "拿不到容器权限" : lastFailure
            return "失败：\(why)"
        }
        var store = storeURL(containerPath: trimmed)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: store.path, isDirectory: &isDir),
              isDir.boolValue else {
            return "失败：容器里没有 PRBPosterExtensionDataStore（\(store.path)）"
        }

        if let pass = runWriteProbe(in: store) { return "通过（\(pass)）" }

        // ★ build291：第一轮写不进别急着判死。
        //   绝大多数「第一次能导、第二次导不进」的机器，这一轮失败不是真的没权限，
        //   而是覆盖记录不实（只读 wrapper / 父目录扩展不递归）。作废记录、
        //   对壁纸库根重新签一次，再写一遍。
        DiagLog.append("probe: 第一轮写入被拒，作废覆盖记录后重试 -> \(store.path)")
        Hotd0g.forgetGrant(store.path)
        _ = grantAccess(to: store.path)
        store = storeURL(containerPath: trimmed)
        if let pass = runWriteProbe(in: store) { return "通过（重新取权后写入 \(pass)）" }

        return "失败：目录可读但写不进（wrapper 没带写权限，或扩展不递归到这一层）"
    }

    /// 真写一个探针文件、读回、再删掉。成功返回描述，失败返回 nil（原因进 DiagLog）。
    private static func runWriteProbe(in store: URL) -> String? {
        let probe = store.appendingPathComponent(".vellum-write-probe-\(getpid())")
        let payload = Data("vellum-probe".utf8)
        do {
            try payload.write(to: probe, options: .atomic)
            let readBack = (try? Data(contentsOf: probe)) ?? Data()
            try? FileManager.default.removeItem(at: probe)
            guard readBack == payload else { return nil }
            return "写入 \(payload.count) B、读回一致，探针已删除"
        } catch {
            try? FileManager.default.removeItem(at: probe)
            DiagLog.append("probe: 写入失败 \(error.localizedDescription) -> \(store.path)")
            return nil
        }
    }

    // MARK: - 通道诊断（fix54）

    /// 一次问清「能不能写 / 为什么不能写」，免得界面上只有一句「不可用」。
    struct ChannelReport {
        let direct: Bool
        let storeKind: PosterStoreKind
        let channel: String
        let headline: String
        let detail: String
    }

    private static var reportCache: [String: ChannelReport] = [:]
    /// 最近一次取权失败的人话原因（BadQuery / MCM27 都会写这里）。
    private(set) static var lastFailure: String = ""

    static func diagnose(containerPath: String) -> ChannelReport {
        let key = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        let cached = reportCache[key]
        lock.unlock()
        if let cached { return cached }

        let report = computeReport(containerPath: key)
        // ⚠️ 只缓存「能用」的结论。失败结论可能是临时状态（比如第一次探测时
        //    PosterBoard 容器还没被系统建出来），缓存住就会一直误报不可用。
        if report.direct {
            lock.lock()
            reportCache[key] = report
            lock.unlock()
        }
        return report
    }

    /// 重新探测（用户点「重新检查」/ 换了容器路径时调）。
    static func resetChannelCache() {
        lock.lock()
        reportCache.removeAll()
        grantedContainers.removeAll()
        lastFailure = ""
        lock.unlock()
        // ★ build289：壁纸库目录解析结果也要一起作废 —— 换通道后租约映射变了，
        //   上一轮按旧映射拼出来的路径可能已经指不到任何东西。
        storeBaseCacheLock.lock()
        storeBaseCache.removeAll()
        storeBaseCacheLock.unlock()
    }

    private static func computeReport(containerPath: String) -> ChannelReport {
        let channel = MCM27.channelLabel
        guard !containerPath.isEmpty else {
            return ChannelReport(
                direct: false, storeKind: .none, channel: channel,
                headline: "没有容器路径 —— 先在上一步查一次容器。",
                detail: "缺少 PosterBoard 容器路径。"
            )
        }

        let granted = grantAccess(to: containerPath)
        let store = storeURL(containerPath: containerPath)   // 租约生效后重新拼
        let kind = storeKind(at: containerPath)

        guard granted else {
            lock.lock()
            let reason = lastFailure.isEmpty ? "拿不到容器的沙盒扩展。" : lastFailure
            lock.unlock()
            return ChannelReport(
                direct: false, storeKind: kind, channel: channel,
                headline: "没权限：拿不到容器的沙盒扩展，本机直写用不了。",
                detail: "\(reason)\n新通道：\(MCM27.statusSummary)"
            )
        }

        switch kind {
        case .live:
            return ChannelReport(
                direct: true, storeKind: .live, channel: channel,
                headline: "本机直写可用（\(channel)），不需要配对、不需要回环隧道。",
                detail: "容器里有 SQLite / 画廊索引，是系统正在读的那份库。"
            )
        case .mirrorOnly:
            return ChannelReport(
                direct: false, storeKind: .mirrorOnly, channel: channel,
                headline: "写得动，但这份库不是系统在读的那份。",
                detail: "只有 Extensions/descriptors/，没有 SQLite 与画廊索引 —— 写进去系统也不会认。先确认容器路径对不对。"
            )
        case .none:
            return ChannelReport(
                direct: false, storeKind: .none, channel: channel,
                headline: "权限拿到了，但容器里没有壁纸库。",
                detail: "\(store.path) 下面找不到 PRBPosterExtensionDataStore。"
            )
        }
    }

    /// 依次尝试缓存路径与固定路径，返回第一个可直写的容器。
    static func firstWritableContainer(preferred: [String]) -> String? {
        var seen = Set<String>()
        for candidate in preferred + [defaultContainerPath] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            if canWriteInPlace(containerPath: trimmed) { return trimmed }
        }
        return nil
    }

    // MARK: - 租约（fix56）

    /// 当前租约覆盖的目标容器（真实路径）。
    private static var leaseTarget: String = ""
    /// 当前租约下**实际能用**的路径（class-7 是 app group 的 `Library/Caches` 链接）。
    private static var leaseLink: String = ""

    /// 把真实路径映射成当前租约可访问的路径。
    ///
    /// ⭐ fix56 的核心。containermanagerd 签出来的扩展只覆盖它自己拼的那条
    /// `<app group>/Library/Caches`，**不覆盖 symlink 解析后的真实路径**。
    /// 旧版拿到 handle 之后仍然用真实路径读写，所以 `code` 明明是 26（有效 handle），
    /// `isReadableFile` 依然 false —— 这就是「新漏洞一直没通道」的真正原因。
    static func actual(_ path: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        guard !leaseTarget.isEmpty, !leaseLink.isEmpty, leaseTarget != leaseLink else { return path }
        if path == leaseTarget { return leaseLink }
        if path.hasPrefix(leaseTarget + "/") {
            return leaseLink + path.dropFirst(leaseTarget.count)
        }
        return path
    }

    /// 当前租约可访问的容器路径（给下游拼相对路径用）。
    static func leasedContainer(_ containerPath: String) -> String {
        actual(containerPath)
    }

    static func leaseInfo() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard !leaseTarget.isEmpty else { return "无" }
        return leaseTarget == leaseLink ? leaseTarget : "\(leaseTarget) → \(leaseLink)"
    }

    /// 结束租约：释放扩展 + 还原 app group 的 `Library/Caches`。
    static func endLease() {
        lock.lock()
        let link = leaseLink
        let handles = retainedHandles
        retainedHandles.removeAll()
        leaseTarget = ""
        leaseLink = ""
        grantedContainers.removeAll()
        lock.unlock()
        for handle in handles { MCM27.endLease(handle) }
        if !link.isEmpty { DiagLog.append("lease: 结束租约 \(link)") }
    }

    /// fix63：给「清理」这类**外部链路**用的独占租约会话。
    ///
    /// app group 的 `Library/Caches` 只有一个 symlink 槽位，谁签谁占。所以外部链路
    /// 必须：① 串行（同一时刻只有一段会话）；② 无论成功失败都还原。
    /// 漏还原不仅会让下一次取权全变 -2（class-2 熔断随后打满变 -7），
    /// 还会把壁纸链路正在用的映射路径指向别处。
    ///
    /// - Returns: body 的返回值；签租约失败返回 nil。
    /// ⚠️ fix65：必须是**可重入**锁。`runSession` 会嵌套调用
    /// （`clean()` 里包一层，`scan()` 里又包一层，`wipeEscaped` 再来一层），
    /// 用普通 `NSLock` 会当场自死锁。
    private static let sessionLock = NSRecursiveLock()

    /// fix65：会话嵌套深度。归零时才真正结束租约。
    private static var sessionDepth = 0

    static func runWithLease<T>(containerPath: String, _ body: (String) -> T) -> T? {
        let trimmed = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard beginLease(containerPath: trimmed) != nil else { return nil }
        defer { endLease() }
        return body(actual(trimmed))
    }

    /// fix65：一段**会话租约** —— 整段扫描 / 清理里只签一次。
    ///
    /// 为什么必须有：class-2 回退**一个进程只有 2 次额度**。
    /// 「其他 App」签一次、「共享群组」再签一次、清理时又各签一次，
    /// 加起来就超了 ⇒ 后面的分类全部失败，界面显示「没权限」。
    /// 但漏洞本身是好的，是这里把自己熔断了。
    ///
    /// 可重入：嵌套调用只累加深度，最外层退出时才 `endLease()` 还原。
    static func runSession<T>(_ body: () -> T) -> T {
        sessionLock.lock()
        sessionDepth += 1
        defer {
            sessionDepth -= 1
            if sessionDepth == 0 { endLease() }
            sessionLock.unlock()
        }
        return body()
    }

    /// 会话内取一条覆盖 `containerPath` 的租约，返回**该拿去访问的路径**。
    ///
    /// 已有租约覆盖就直接映射、**不重新签**（避免烧掉 class-2 额度，
    /// 也不会把壁纸链路正在用的映射顶掉）。必须在 `runSession` 内调用。
    static func sessionLease(_ containerPath: String) -> String? {
        let trimmed = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        let covered = !leaseTarget.isEmpty && !leaseLink.isEmpty
            && (trimmed == leaseTarget || trimmed.hasPrefix(leaseTarget + "/"))
        lock.unlock()
        if covered { return actual(trimmed) }
        guard beginLease(containerPath: trimmed) != nil else { return nil }
        return actual(trimmed)
    }

    /// 一次导入里 BadQuery 返回的 handle 集合（endLease 时统一释放）。
    private static var retainedHandles: [Int64] = []

    /// 反映射：把租约链接路径还原成真实路径。
    /// ⚠️ 拿着映射后的路径再去 escape 会造出自指的 symlink
    /// （`Caches -> <group>/Library/Caches/Library/...` → ELOOP），必须挡住。
    static func realPath(_ path: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        guard !leaseTarget.isEmpty, !leaseLink.isEmpty, leaseLink != leaseTarget else { return path }
        if path == leaseLink { return leaseTarget }
        if path.hasPrefix(leaseLink + "/") {
            return leaseTarget + path.dropFirst(leaseLink.count)
        }
        return path
    }

    static func grantAccess(to containerPath: String) -> Bool {
        let target = realPath(containerPath)
        // 内核直刷：进程已通过 3106 内核链脱沙盒，系统级读写已放开，
        // 不需要（也不应再）走 bad_query / MCM27 沙盒扩展 —— 那些原语在
        // 已脱沙盒状态下可能反过来破坏内核结构。直接放行，走普通文件写入。
        if KernelDirect.shouldBypassSandboxGrant() {
            DiagLog.append("grant: 内核直刷已脱沙盒，跳过沙盒逃逸 -> \(target)")
            return true
        }

        // ★ build254：hotd0g 通道走自己的取权路径。
        //
        //   为什么不能复用下面的租约机器：class-7 那套要建 `<group>/Library/Caches`
        //   symlink、占唯一的 Caches 槽位、还要在结束时逐个 end。hotd0g 签的是
        //   普通的 `com.apple.app-sandbox.read-write` 扩展，签完进程内一直有效、
        //   没有槽位、没有映射、没有额度 —— 塞进租约机器反而会把它拆掉。
        // ★ build289：判据从「UI 侧 active 标记」换成「能力本身」。
        //
        //   以前只有调度器 `activate(.hotd0g)` 之后才走这条路。自检页、
        //   开机自检、图标工坊、第一次导入之前的容器定位，只要有一处忘了
        //   activate，`active` 就是 nil → 掉进下面 class-7/class-13 的旧租约机器
        //   → 在 iOS 26/27 上必然 -6/-3 → 每个候选都不可写 → 「缺少容器路径」。
        //   这跟机型无关，是「谁先调」的时序问题，换台手机（或没缓存）就复现。
        //   hotd0g 已经连上、且没有别的通道正在跑（active == nil）时，直接用能力。
        let hotd0gPath = WallpaperChannelRouter.active == .hotd0g
            || (WallpaperChannelRouter.active == nil && Hotd0g.hotd0gReady)
        if hotd0gPath {
            let outcome = hotd0gGrantCovering(target)
            DiagLog.append("hotd0g-grant: \(target) ok=\(outcome.ok) via=\(outcome.via) — \(outcome.detail)")
            lock.lock()
            if outcome.ok {
                grantedContainers.insert(target)
                lastFailure = ""
            } else {
                lastFailure = outcome.detail
            }
            lock.unlock()
            return outcome.ok
        }
        lock.lock()
        // 当前租约已经覆盖这个路径（同一容器或它下面）→ 直接算通过。
        // 不能再去要一次更深的权限：app group 只有一个 `Library/Caches`，
        // 换一次就把上面的映射全废了。
        let covered = !leaseTarget.isEmpty
            && (target == leaseTarget || target.hasPrefix(leaseTarget + "/"))
        let cached = grantedContainers.contains(target)
        let hasActiveLease = !leaseTarget.isEmpty || !leaseLink.isEmpty
            || !retainedHandles.isEmpty || !grantedContainers.isEmpty
        lock.unlock()
        if covered || cached { return true }

        // ⚠️ fix66 —— 租约泄漏的根治点（HANDOFF 4.1）。
        // app group 的 `Library/Caches` 只有**一个** symlink 槽位。以前换目标时
        // 只把 leaseTarget/leaseLink 覆盖掉、旧 handle 直接丢进垃圾桶：
        //   ① 孤儿 class-7 handle 永远不 endLease；
        //   ② 重建 symlink 时会把上一轮的 Caches 备份 `bak` 删掉，
        //      于是 MCM27EndEscape 再也还原不回来；
        //   ⇒ Caches 永久断链 → 后续取权全 -2 → class-2 熔断打满 → 全 -7，
        //      表现就是「清理 / 其他功能全部打不开」。
        // 正解：换目标前先 `endLease()`，让它逐个 end 所有 handle 并把
        // symlink 还原成真目录，再签新的。
        if hasActiveLease {
            endLease()
            DiagLog.append("lease: 换目标前已完整归还旧租约 -> \(target)")
        }

        // fix62：调度器执行期间按当前通道选原语；平时 channel 为 nil，行为不变。
        let result = BadQuery.grantAccess(
            atPath: target, channel: WallpaperChannelRouter.active)
        guard result.ok else {
            DiagLog.append("bad_query DENIED \(target) code=\(result.code) msg=\(result.message)")
            lock.lock()
            lastFailure = result.message
            lock.unlock()
            return false
        }
        DiagLog.append("bad_query OK \(target)"
            + (result.link.isEmpty ? "" : " link=\(result.link)"))

        lock.lock()
        if !result.link.isEmpty && result.link != target {
            // class-7：扩展只覆盖 `<group>/Library/Caches` 这条链接路径。
            // 记下 target↔link 供 actual() 映射，并把 handle 留给 endLease() 还原。
            leaseTarget = target
            leaseLink = result.link
            grantedContainers.removeAll()
            retainedHandles.removeAll()
            retainedHandles.append(result.code)
        } else {
            // class-2 / 旧通道：扩展直接覆盖真实路径，没有 symlink 需要还原。
            // 这类 handle 进程内一直有效，不记进 retainedHandles，避免
            // MCM27EndEscape 误把当前 class-7 的 Caches 链接拆掉。
            leaseTarget = ""
            leaseLink = ""
            grantedContainers.removeAll()
            grantedContainers.insert(target)
            retainedHandles.removeAll()
        }
        lastFailure = ""
        lock.unlock()
        return true
    }

    /// ★ build291：hotd0g 取权 + **可写复核**。
    ///
    /// 为什么要复核：`Hotd0g.grant` 回的 `ok` 只代表「daemon 给了 wrapper / 目标能
    /// open」，不代表这个进程写得动**这一层**。真机上两种假阳性都见过：
    ///
    ///   ① 扩展只带了 `app-sandbox.read`，`access(R_OK)` 通过、`access(W_OK)` 不过；
    ///   ② 扩展签在父目录上，对子目录不递归（只有那一条字面路径可用）。
    ///
    /// 两者的表现完全一样：自检写「可读写」，真正建目录 / 拷文件时报
    /// `NSFileWriteNoPermission`。第一次导入之所以能成，是因为那一轮扩展是真签的；
    /// 第二次命中「已覆盖」的假缓存就直接复用，于是必挂 —— 这就是
    /// 「个别用户第一次成功、再导就不行」的成因。
    ///
    /// 复核不过就作废覆盖记录逼它真签一次；还不过就对上层（最多 3 层，
    /// 到壁纸库根为止）各签一次，因为扩展通常至少覆盖到那一级。
    private static func hotd0gGrantCovering(_ target: String) -> (ok: Bool, via: String, detail: String) {
        let first = Hotd0g.grant(target, timeout: 3)
        if first.ok && isWritable(target) {
            return (true, "self", first.detail)
        }

        // 第一轮「说通了但写不动」→ 作废记录，强制重新签。
        Hotd0g.forgetGrant(target)
        let second = Hotd0g.grant(target, timeout: 3)
        if second.ok && isWritable(target) {
            return (true, "retry", second.detail)
        }

        for parent in coverCandidates(for: target) {
            let g = Hotd0g.grant(parent, timeout: 2.5)
            if g.ok && isWritable(target) {
                return (true, "parent:\(parent)", g.detail)
            }
        }

        let detail = second.detail.isEmpty ? first.detail : second.detail
        return (false, "none",
                detail.isEmpty ? "目标不可写（wrapper 不带写权限，或扩展不递归到这一层）" : detail)
    }

    /// 由深到浅的「该改签哪一层」候选（最多 4 层，绝不签到大根）。
    private static func coverCandidates(for path: String) -> [String] {
        var out: [String] = []
        var url = URL(fileURLWithPath: path)
        for _ in 0..<3 {
            url = url.deletingLastPathComponent()
            let p = url.path
            guard p.count > 1,
                  p != "/private/var", p != "/private", p != "/" else { break }
            out.append(p)
        }
        return out
    }

    /// 这一层**现在**能不能建 / 删条目。
    /// 目录存在 → 直接问 W_OK；目录还不存在（要建）→ 问父目录 W_OK。
    private static func isWritable(_ path: String) -> Bool {
        let p = actual(path)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: p, isDirectory: &isDir) {
            return access(p, W_OK) == 0
        }
        let parent = (p as NSString).deletingLastPathComponent
        return access(parent, W_OK) == 0
    }

    /// 建立租约并返回**可访问的**容器路径；失败返回 nil。
    /// 走完整流程前调用一次，之后所有路径都用它的返回值拼。
    /// ⚠️ fix66：**不要**在这里手动清空 leaseTarget/leaseLink —— 那样会丢掉
    /// 上一条链接的真实路径，之后再也还原不了。`grantAccess` 现在会在换目标前
    /// 自己 `endLease()`，干净交还旧租约。
    static func beginLease(containerPath: String) -> String? {
        let trimmed = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        grantedContainers.remove(trimmed)
        lock.unlock()
        guard grantAccess(to: trimmed) else { return nil }
        return actual(trimmed)
    }

    static func storeURL(containerPath: String) -> URL {
        // ⚠️ 先拼完整路径再映射：租约可能是建在 store 目录（深一层）上的，
        //    只映射 containerPath 会漏掉那一层。
        let raw = storeBase(containerPath: containerPath)
        return URL(fileURLWithPath: actual(raw), isDirectory: true)
    }

    // MARK: - ★ build289 · 壁纸库目录自适应（不再写死一层相对路径）

    /// 旧实现只有 `Library/Application Support/PRBPosterExtensionDataStore` 这一条。
    /// 系统换布局（或某些机型/系统版本的宿主不是 PosterBoard 自己）时，这条
    /// 固定路径不存在 → `storeKind` 一律返回 `.none` → 所有候选都被判「没有系统索引」
    /// → 「缺少 PosterBoard 容器路径」。
    /// 这里加一层兜底：固定路径不存在时，在容器里浅层找同名的数据目录。
    /// 结果按容器缓存，找到一次以后不再扫。
    private static let storeBaseCacheLock = NSLock()
    private static var storeBaseCache: [String: String] = [:]

    static func storeBase(containerPath: String) -> String {
        let container = containerPath.hasSuffix("/")
            ? String(containerPath.dropLast())
            : containerPath
        storeBaseCacheLock.lock()
        if let hit = storeBaseCache[container] {
            storeBaseCacheLock.unlock()
            return hit
        }
        storeBaseCacheLock.unlock()

        let fixed = container + "/" + storeRelativePath
        var resolved = fixed
        var found = FileManager.default.fileExists(atPath: actual(fixed))
        if !found {
            if let alt = searchStoreBase(in: container) {
                resolved = alt
                found = true
                DiagLog.append("store: 固定布局不存在，改用 \(alt)")
            }
        }

        // ★ build290：只有**确认存在**才写缓存。
        //   旧版不管找没找到都把结论记下来 —— 第一次调用发生在「还没拿到权限」时，
        //   搜不到 → 缓存一个不存在的固定路径 → 之后即使权限到手也永远不再搜，
        //   整台机器就固定死在「容器里没有壁纸库」。
        if found {
            storeBaseCacheLock.lock()
            storeBaseCache[container] = resolved
            storeBaseCacheLock.unlock()
        }
        return resolved
    }

    /// 在容器里找 `PRBPosterExtensionDataStore`（最多浅扫两层，不递归全盘）。
    /// ★ build290：查找面放宽 —— 补上 `Library/Application Support`，
    /// 并接受名字里**含** `PosterExtensionDataStore` 的变体
    /// （系统换过命名/加过后缀的机型上，精确同名永远找不到）。
    private static func searchStoreBase(in container: String) -> String? {
        let fm = FileManager.default
        let names = ["PRBPosterExtensionDataStore", "PosterExtensionDataStore"]

        for guess in ["/Library/Application Support/", "/Library/PosterBoard/",
                      "/Library/Caches/", "/Library/", "/Documents/"] {
            for name in names {
                let path = container + guess + name
                if fm.fileExists(atPath: actual(path)) { return path }
            }
        }

        for sub in ["/Library/Application Support", "/Library", "/Documents", "/Library/Caches"] {
            let dir = container + sub
            guard let children = try? fm.contentsOfDirectory(atPath: actual(dir)) else { continue }
            for child in children.prefix(48) {
                // 直接命中变体名（含匹配，不区分大小写）
                if child.lowercased().contains("posterextensiondatastore") {
                    return dir + "/" + child
                }
                for name in names {
                    let path = dir + "/" + child + "/" + name
                    if fm.fileExists(atPath: actual(path)) { return path }
                }
            }
        }
        return nil
    }

    /// Returns the live generation folder (the highest numbered folder that
    /// actually contains extension descriptors).
    static func detectGeneration(containerPath: String) -> Int? {
        let store = storeURL(containerPath: containerPath)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: store,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let candidates = entries.compactMap { url -> Int? in
            guard let value = Int(url.lastPathComponent) else { return nil }
            let extensions = url.appendingPathComponent("Extensions", isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: extensions.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return value
        }
        return candidates.max()
    }

    /// 描述符的落点只有 `descriptors/` 一个是对的（2026-10-28 两轮取证后的定论）。
    ///
    /// | 桶 | 真机数量 | `poster` 表 | 系统索引 | 是什么 |
    /// |---|---|---|---|---|
    /// | `descriptors/` | 6 | 0/6 | `…-gallery-index.json`（200 条全在这） | **合集里的画廊卡 ← 我们该写这里** |
    /// | `configurations/` | 140 | 140/140 | `…-switcher-index.json`（200 条全在这） | 用户从合集点选后由系统生成的实例 |
    ///
    /// ⚠️ fix24 曾把带本体的包改写成 `configurations/`，真机结果仍然是黑屏 ——
    /// 手写进去的 configuration 没有注册行，系统不认。**别再把落点搬到 configurations。**
    /// 反证：fix9 那条"曾经能用"的 `7297B677#95420`（id 是五位号 = 我们的改写）
    /// 就在 `com.apple.WallpaperKit.CollectionsPoster/descriptors/` 里；
    /// 同一目录下的 `05717007`（Ding8）还带着 `RuntimeSnapshotMetadata-lock/home.plist`，
    /// 说明 descriptors 里的条目是能被系统真正渲染的。
    ///
    /// 真正的病根不在桶，在**扩展**：见 `userWallpaperExtension`。
    enum PosterBucket: String {
        case descriptors
        case configurations
    }

    /// fix25：真机上用户导入的壁纸**全部**挂在 `com.apple.WallpaperKit.CollectionsPoster` 下
    /// （140 个实例 + fix9/3105 的 descriptor 条目，无一例外）。
    /// `com.apple.MercuryPoster` 在 iOS 27 只承载 celosia / fluidity 那 8 张系统主视觉卡，
    /// **没有一张用户壁纸**；把参数化壁纸塞进去，扩展拿不到自己认识的 look
    /// （崩溃签名 = `MercuryPosterExtension -[PREditor _refetchLooksAndBuildUI] SIGABRT`），
    /// 表现就是「卡片在、画面全黑」。
    ///
    /// 为什么会判错：包是双根结构，`findDescriptorsWithExtensions` 优先走 `Container/` 深路径
    /// （为了不重复安装），而深路径里写着 `…/Extensions/com.apple.MercuryPoster/descriptors/…`，
    /// `determineExtension()` 第一步就把它当成了宿主。**那个 Mercury 是打包器套的壳。**
    /// 从扁平根 `descriptors/<UUID>/` 走时，同一条函数会在第 2 步读 `suggestionMetadata` 的
    /// NSKeyedArchiver，里面写的是 `com.apple.WallpaperKit.CollectionsPoster` —— 那才是对的。
    /// 所以判据改成「包里有没有壁纸本体」，不再看路径里写着谁。
    static let userWallpaperExtension = "com.apple.WallpaperKit.CollectionsPoster"

    static func bucketURL(
        containerPath: String,
        generation: Int,
        extensionID: String,
        bucket: PosterBucket
    ) -> URL {
        storeURL(containerPath: containerPath)
            .appendingPathComponent("\(generation)/Extensions/\(extensionID)/\(bucket.rawValue)", isDirectory: true)
    }

    static func descriptorsURL(
        containerPath: String,
        generation: Int,
        extensionID: String
    ) -> URL {
        bucketURL(
            containerPath: containerPath,
            generation: generation,
            extensionID: extensionID,
            bucket: .descriptors
        )
    }

    static func configurationsURL(
        containerPath: String,
        generation: Int,
        extensionID: String
    ) -> URL {
        bucketURL(
            containerPath: containerPath,
            generation: generation,
            extensionID: extensionID,
            bucket: .configurations
        )
    }

    static func install(
        descriptorURL: URL,
        containerPath: String,
        generation: Int,
        extensionID: String,
        destinationName: String,
        bucket: PosterBucket = .descriptors
    ) throws {
        let targetDirectory = bucketURL(
            containerPath: containerPath,
            generation: generation,
            extensionID: extensionID,
            bucket: bucket
        )

        try prepareWritableDirectory(targetDirectory, containerPath: containerPath)

        let destination = targetDirectory.appendingPathComponent(destinationName, isDirectory: true)
        do {
            try copyDescriptor(descriptorURL, to: destination)
        } catch {
            // ★ build291：写入被拒时**不要**直接当失败。
            //
            //   假阳性（只读 wrapper / 父目录扩展不递归）只有真写一次才暴露：
            //   第一次导入时扩展是真签的，能写；之后命中「已覆盖」缓存的那一轮
            //   就报 513、然后被当成通道失败回退隧道 —— 用户看到的就是
            //   「第一次能导、第二次导不进去」。这里作废覆盖记录、重新取权，再写一遍。
            DiagLog.append("install: 写入被拒（\(error.localizedDescription)），重新取权后重试")
            Hotd0g.forgetGrant(targetDirectory.path)
            try prepareWritableDirectory(targetDirectory, containerPath: containerPath, force: true)
            try copyDescriptor(descriptorURL, to: destination)
        }
    }

    /// 拷贝一份 descriptor 目录（先删同名的旧条目）。
    private static func copyDescriptor(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: source, to: destination)
    }

    /// 确保目标目录存在且**确实写得动**。
    private static func prepareWritableDirectory(
        _ targetDirectory: URL,
        containerPath: String,
        force: Bool = false
    ) throws {
        let fm = FileManager.default
        if force {
            Hotd0g.forgetGrant(targetDirectory.path)
        }

        // Match the proven direct path: grant the concrete descriptor folder
        // when it already exists. Only fall back to the container root when
        // the extension folder has to be created first.
        if !grantAccess(to: targetDirectory.path) {
            guard grantAccess(to: containerPath) else {
                throw DirectWriteError.accessDenied
            }
            try? fm.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
            // fix62：这一路也是壁纸直写，跟着当前通道走，别偷偷换回默认原语。
            //
            // ★ build291：以前这里直接调 `BadQuery.grantAccess` —— 在 hotd0g
            //   单通道模式下等于把原语换回 class-7/13，iOS 26/27 上必然 -6/-3，
            //   目录建出来了也照样写不进。改回 `grantAccess`，让它按当前通道选
            //   （hotd0g 就签 hotd0g，老通道才走 bad_query）。
            _ = grantAccess(to: targetDirectory.path)
        }

        if !isWritable(targetDirectory.path) {
            DiagLog.append("install: 目标目录仍不可写 -> \(targetDirectory.path)")
        }
    }

    static func remove(
        containerPath: String,
        generation: Int,
        extensionID: String,
        destinationName: String,
        bucket: PosterBucket = .descriptors
    ) -> Bool {
        let target = bucketURL(
            containerPath: containerPath,
            generation: generation,
            extensionID: extensionID,
            bucket: bucket
        ).appendingPathComponent(destinationName, isDirectory: true)
        guard grantAccess(to: target.deletingLastPathComponent().path)
            || grantAccess(to: containerPath) else { return false }

        do {
            try FileManager.default.removeItem(at: target)
            return true
        } catch {
            // ★ build291：删除同样是写操作，假覆盖在这里一样会露头。
            //   重签一次再删，删不掉才作罢。
            let parent = target.deletingLastPathComponent().path
            Hotd0g.forgetGrant(parent)
            guard grantAccess(to: parent) || grantAccess(to: containerPath) else {
                return !FileManager.default.fileExists(atPath: target.path)
            }
            do {
                try FileManager.default.removeItem(at: target)
                return true
            } catch {
                return !FileManager.default.fileExists(atPath: target.path)
            }
        }
    }

    enum DirectWriteError: LocalizedError {
        case accessDenied

        var errorDescription: String? {
            switch self {
            case .accessDenied:
                return "无法取得 PosterBoard 容器的沙盒扩展。"
            }
        }
    }
}

// MARK: - Install ledger

struct WallpaperInstallRecord: Codable, Identifiable, Equatable {
    var id: String { "\(containerPath)|\(generation)|\(extensionID)|\(name)" }
    let containerPath: String
    let generation: Int
    let extensionID: String
    let name: String
    let date: Date
    /// 实际写进壁纸库的号码。fix16 起每次导入都会换成新号（fix14 只换了
    /// Wallpaper.plist、不换目录名 → 黑屏；fix15 完全不换 → 与内置条目撞号
    /// 不显示），所以这里记的是改完之后的号。
    var identifier: Int? = nil
    /// 包内原始的 descriptor.identifier。旧记录没有这个字段（解码为 nil），
    /// 用来在「同一个包再导一次」时删掉上一份，而不是留下两个同名条目。
    var sourceIdentifier: Int? = nil
    /// fix24：这条写进了哪个桶。旧记录没有这个字段 ⇒ nil ⇒ 按 `descriptors` 处理
    /// （fix24 之前所有版本都只写 descriptors，这样老条目仍然删得掉）。
    var bucket: String? = nil

    var posterBucket: DirectWallpaperStore.PosterBucket {
        DirectWallpaperStore.PosterBucket(rawValue: bucket ?? "") ?? .descriptors
    }
}

enum WallpaperInstallLedger {
    private static let defaultsKey = "vellum.wallpaper.installs.v1"
    private static let schemaKey = "vellum.wallpaper.ledger.schema"
    /// 2 = 从这一版开始包内号码不再改写、记录里带 identifier。
    static let currentSchema = 2

    static func records() -> [WallpaperInstallRecord] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let list = try? JSONDecoder().decode([WallpaperInstallRecord].self, from: data) else {
            return []
        }
        return list
    }

    static var count: Int { records().count }

    static func add(_ record: WallpaperInstallRecord) {
        var list = records()
        list.removeAll { $0.id == record.id }
        list.append(record)
        save(list)
    }

    static func remove(_ record: WallpaperInstallRecord) {
        var list = records()
        list.removeAll { $0.id == record.id }
        save(list)
    }

    static func save(_ list: [WallpaperInstallRecord]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    /// 按条件批量剔除记录，返回剔掉了几条。
    /// 「重置收藏」是绕过账本直接删目录的，删完要用这个把账本同步干净，
    /// 否则设置页会一直显示一串已经不存在于磁盘上的条目。
    @discardableResult
    static func removeAll(where shouldRemove: (WallpaperInstallRecord) -> Bool) -> Int {
        let list = records()
        let kept = list.filter { !shouldRemove($0) }
        let removed = list.count - kept.count
        if removed > 0 { save(kept) }
        return removed
    }

    /// 旧版（schema < 2）写进去的描述符都已经无法显示：它们被改过号码，
    /// 与包内 `assets.identifier` 和内容目录名脱节。升级后清理一次，
    /// 能删掉的从账本里移除，删不掉的留着下次再试。
    @discardableResult
    static func migrateLegacyRecords() -> Int {
        let defaults = UserDefaults.standard
        let schema = defaults.integer(forKey: schemaKey)
        guard schema < currentSchema else { return 0 }

        var removed = 0
        var kept: [WallpaperInstallRecord] = []
        if schema < 2 {
            for record in records() where record.identifier == nil {
                if DirectWallpaperStore.remove(
                    containerPath: record.containerPath,
                    generation: record.generation,
                    extensionID: record.extensionID,
                    destinationName: record.name
                ) {
                    removed += 1
                } else {
                    kept.append(record)
                }
            }
        }
        save(kept)
        // 全部清掉了才把 schema 推到最新；还有删不掉的（例如容器暂时拿不到权限），
        // 保持旧值，下次导入再试一次。
        if kept.isEmpty {
            defaults.set(currentSchema, forKey: schemaKey)
        }
        return removed
    }
}

// MARK: - On-device diagnostics

/// 把关键判断落到 `Documents/vellum-diag.log`（可在「文件」里看到，
/// 也能用 AFC 直接拉）。写入路径、容器校验、bad_query 返回码全靠它，
/// 这样排查黑屏不用再靠猜。
enum DiagLog {
    static let fileName = "vellum-diag.log"

    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(fileName)
    }

    private static let lock = NSLock()

    static func append(_ message: String) {
        lock.lock()
        defer { lock.unlock() }

        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        if let size = try? fm.attributesOfItem(atPath: url.path)[.size] as? Int, size > 512_000 {
            try? fm.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: keyURL)
    }

    // MARK: - fix87：高价值诊断行单独一份

    /// 关键词通道。真机取证踩过的坑：cleaner 一次扫描能写上千行 `wq: OK`，
    /// 把 `vellum-diag.log` 顶过 512 KB 后**整份删除**，
    /// 结果把 livephoto / carplay 的结论行也一起删了 —— 等于自己销毁证据。
    /// 这里单独存一份，只放少量结论行，轮转保留最近 200 条。
    static let keyFileName = "vellum-key.log"

    static var keyURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(keyFileName)
    }

    private static let keyLock = NSLock()

    static func note(_ message: String) {
        keyLock.lock()
        defer { keyLock.unlock() }

        let stamp = ISO8601DateFormatter().string(from: Date())
        var lines: [String] = []
        if let text = try? String(contentsOf: keyURL, encoding: .utf8) {
            lines = text.split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
        }
        lines.append("[\(stamp)] \(message)")
        // 只留最近 200 条：够覆盖一次完整的用户操作链，又不会无限涨。
        if lines.count > 200 { lines = Array(lines.suffix(200)) }
        let text = lines.joined(separator: "\n") + "\n"
        try? text.data(using: .utf8)?.write(to: keyURL, options: .atomic)
    }
}
