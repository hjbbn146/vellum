//
//  PosterBoardContainer.swift
//  Vellum
//
//  在**不开配对、不建回环隧道**的前提下，找到系统当前真正在服务的那个壁纸库容器。
//
//  背景（fix20 提出、fix21 用 3105 的安装回执修正）：
//  `PRBPosterExtensionDataStore` 可能同时存在多份：
//    * PosterBoard 的 **app-data 容器**（`/var/mobile/Containers/Data/Application/<UUID>`）：
//      带 `PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3`、`GalleryCache/`、
//      `*-gallery-index.json`，各扩展还有 `staticdescriptors/`、`suggestionDescriptors/`。
//      系统读的是「当前被服务的那一份」。
//    * **SystemGroup** 容器：只有 `Extensions/<ext>/descriptors/`，写进去系统永远读不到。
//    * **过期的 app-data 容器**：PosterBoard 数据被重建（升级/重置/重装）以后，旧容器还留在
//      盘上，里面同样有 SQLite 与索引（历史数据），但已经不再被服务。
//
//  ⚠️ fix21 确认踩的就是第三条。3105 每次安装前会把系统壁纸库现状存进自己的回执
//  （`devdiag/3105-receipts/*.plist` 的 `originalDescriptorNames`）：
//    10-26 06:08:58Z 那次它扫到 `CollectionsPoster` / `MercuryPoster` / `GradientPoster`
//    的描述符列表**全是空的**，随后写进去那条 13,858,938 字节的壁纸是能显示的；
//  而 Vellum 同一小时（fix16 日志 08:18:55Z）扫
//  `/var/mobile/Containers/Data/Application/92EFEF4E…` 看到的是
//  `GradientPoster n=16`、`NanoUniverse n=6`、`CollectionsPoster n=1`（旧的 `7297B677#95420`）。
//  两边条目名**一个都不重合** —— 盘上至少有两份 app-data 容器，Vellum 一直在往
//  不再被服务的那一份写。这同时解释了「fix9 当时能用、后来同样的写法怎么都不行」
//  和「开着隧道也导不进去」：UserDefaults 缓存和 `al_find_app_container` 都还指着旧容器，
//  与配对/隧道本身无关。
//
//  所以本文件的职责：**枚举本机所有能认出来的 PosterBoard 容器，按「系统最近动过谁」排序**，
//  而不是记住某一个路径。判据 = 壁纸库里 SQLite/-wal、画廊索引、GalleryCache 的最新 mtime。
//  排序后第一名当写入目标，其余带索引的容器一并镜像写入（fix21 双写），
//  这样「哪份在服务」即使判错也不会导不进去。
//

import Foundation

enum PosterBoardContainer {

    struct Found: Sendable {
        let path: String
        /// 用哪条途径拿到的，写进诊断日志。
        let method: String
        let kind: DirectWallpaperStore.PosterStoreKind
        /// 壁纸库最近被动过的时间（系统在服务它的证据），拿不到为 nil。
        let lastTouched: Date?
        /// 该容器里合集（CollectionsPoster）现有条数，用于日志对照。
        let descriptorCount: Int
        /// 该容器自己的 generation 目录号（两份容器可能不同）。
        let generation: Int
    }

    private static let posterBoardBundleID = "com.apple.PosterBoard"
    private static let galleryExtension = "com.apple.WallpaperKit.CollectionsPoster"

    /// 首选目标之外，最多再镜像写入几份带索引的容器。
    static let maxMirrorContainers = 2

    // MARK: - 入口

    // ★ build282：扫描互斥 + 结果缓存。
    //
    // 自检页 onAppear、点「实测」、导入、图标工坊都会要一次容器定位。
    // 旧版每次都是完整重扫，而且没有任何互斥 —— 两轮扫描同时在跑时，
    // 它们共享同一条 siriactionsd 连接和同一个 `hd_set_resolve_timeout`
    // 全局变量，会互相把超时改掉、互相打断 XPC，最坏结果是**谁都不成功**，
    // 界面表现就是「一直检测」。
    //
    // 这里加两层保护：① 同一时刻只允许一轮扫描，后来者直接拿上一轮结果；
    // ② 30 秒内同一 cachedPath 直接复用结果（容器在一次安装内几乎不变）。
    private static let scanLock = NSLock()
    private static var scanInFlight = false
    private static var lastScanAt: Date?
    private static var lastScanCachedPath: String?
    private static var lastScanResult: [Found] = []

    static func invalidateCache() {
        scanLock.lock()
        lastScanAt = nil
        lastScanResult = []
        scanLock.unlock()
    }

    static func candidates(cachedPath: String, log: (String) -> Void) -> [Found] {
        scanLock.lock()
        if scanInFlight {
            let cached = lastScanResult
            scanLock.unlock()
            log("resolve: 另一轮扫描还在跑，直接复用上一轮结果（\(cached.count) 个带索引容器）")
            return cached
        }
        if let at = lastScanAt, Date().timeIntervalSince(at) < 30,
           lastScanCachedPath == cachedPath, !lastScanResult.isEmpty {
            let cached = lastScanResult
            scanLock.unlock()
            log("resolve: 30 秒内刚扫过，复用结果（\(cached.count) 个带索引容器，cachedPath=\(cachedPath.isEmpty ? "(空)" : cachedPath)）")
            return cached
        }
        scanInFlight = true
        scanLock.unlock()

        let ranked = computeCandidates(cachedPath: cachedPath, log: log)

        scanLock.lock()
        lastScanAt = Date()
        lastScanCachedPath = cachedPath
        lastScanResult = ranked
        scanInFlight = false
        scanLock.unlock()
        return ranked
    }

    private static func computeCandidates(cachedPath: String, log: (String) -> Void) -> [Found] {
        var paths: [(path: String, method: String)] = []
        var seen = Set<String>()

        func add(_ raw: String?, _ method: String) {
            guard let raw, !raw.isEmpty else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/"), seen.insert(trimmed).inserted else { return }
            paths.append((trimmed, method))
        }

        // 0) 之前存下来的路径：当成候选之一，不再当成结论。
        add(cachedPath.isEmpty ? nil : cachedPath, "cached")
        // 1) 便宜的两条先试（几十毫秒，失败也快）。
        add(viaLaunchServices(log: log), "launchservices")
        add(BadQuery.containerPath(for: posterBoardBundleID), "containermanager")
        // 1.5) ★ build254：hotd0g 拿到 `Containers/Data` 之后，直接按容器的
        //      metadata 找 PosterBoard —— 这条路不依赖 containermanagerd，
        //      也不依赖 inode 暴力枚举（两者都是旧沙盒逃逸的配套能力）。
        for path in viaHotd0g(log: log) { add(path, "hotd0g-scan") }
        // 1.6) ★ build290：**免权限**全卷 inode 扫描，直接按目录名找壁纸库本身。
        //
        //   为什么加这条：上面几条要么依赖 containermanagerd / LaunchServices，
        //   要么依赖「先拿到 Containers/Data 的读权限」。新系统（iOS 27.x RC）
        //   把前两条按签名身份收紧了，第三条又要求 readdir —— 于是「hotd0g
        //   自检显示可用、容器却一个都认不出来」。但 `fsgetpath` 按 inode 反查
        //   路径**不需要目标目录的读权限**，可以直接把盘上所有
        //   `…/PRBPosterExtensionDataStore` 连同它的容器根一起列出来。
        //   这条路跟签名、跟逃逸是否生效都无关，是最后一道「一定能看见」的网。
        for path in viaStoreInodeScan(log: log) { add(path, "store-scan") }
        // 2) ⭐ fix56：inode 枚举。沙盒不让 readdir 别人的容器目录，只能靠
        //    `fsgetpath` 按 inode 反查（kamui 的 bq_list / worse_query 的 pathleak）。
        //    这条是唯一在本机没 tunnel、没配对时还能认出壁纸库的路子，放最后但最顶用。
        let scanned = viaMetadataScan(log: log)
        for path in scanned { add(path, "inode-scan") }

        var probed: [Found] = []
        for entry in paths {
            guard let probe = probe(entry.path, method: entry.method, log: log) else { continue }
            probed.append(probe)
        }

        // 排序：先活库后镜像（判据放宽后仍要优先用系统在服务的那份），
        // 再比 mtime（新的那份在被服务），最后比条目数（多的更像真身）。
        let ranked = probed.sorted { a, b in
            let aliveA = (a.kind == .live)
            let aliveB = (b.kind == .live)
            if aliveA != aliveB { return aliveA }
            if a.lastTouched != b.lastTouched {
                if let x = a.lastTouched, let y = b.lastTouched { return x > y }
                return a.lastTouched != nil
            }
            return a.descriptorCount > b.descriptorCount
        }
        for (index, item) in ranked.enumerated() {
            let stamp = item.lastTouched.map { ISO8601DateFormatter().string(from: $0) } ?? "未知"
            log("resolve: 候选#\(index + 1) \(item.path) method=\(item.method) "
                + "kind=\(describe(item.kind)) touched=\(stamp) gen=\(item.generation) "
                + "gallery_n=\(item.descriptorCount)")
        }
        if ranked.isEmpty {
            log("resolve: \(paths.count) 个候选里没有一个带系统索引")
        }
        return ranked
    }

    /// 首选容器（带索引里最新的那份）；一个都没有时返回 nil。
    static func resolve(cachedPath: String, log: (String) -> Void) -> Found? {
        candidates(cachedPath: cachedPath, log: log).first
    }

    /// ★ build275：自检 / 实测页专用的解析入口。
    ///
    /// 通道自检、全通道实测、hotd0g 实测这三处原来都直接读 `posterBoardContainer`
    /// 缓存 —— 只要用户还没成功导入过壁纸，这个值就是空的，自检只能显示
    /// 「没有容器路径」，等于什么都没测。这里把候选枚举连**过程日志**一起返回：
    /// 命中时能说清是哪条途径找到的，缺失时能说清每条途径为什么没命中。
    ///
    /// 只读：枚举里只建租约、读 metadata，不写设备。
    struct SelfCheckResult: Sendable {
        var container: String = ""
        var method: String = ""
        var generation: Int = 0
        var descriptorCount: Int = 0
        var log: [String] = []

        var found: Bool { !container.isEmpty }
    }

    /// 跑一遍完整候选枚举（cached → launchservices → containermanager →
    /// hotd0g-scan → inode-scan），返回第一名 live 容器与逐条日志。
    static func resolveForSelfCheck(cachedPath: String) -> SelfCheckResult {
        var lines: [String] = []
        let ranked = candidates(cachedPath: cachedPath, log: { lines.append($0) })
        guard let first = ranked.first else {
            return SelfCheckResult(log: lines)
        }
        return SelfCheckResult(container: first.path,
                               method: first.method,
                               generation: first.generation,
                               descriptorCount: first.descriptorCount,
                               log: lines)
    }

    /// 带超时的异步入口：枚举失败或卡住都不许把导入流程拖死。
    /// 超时返回空数组，调用方按原来的容器继续走。
    /// ⚠️ fix56：inode 枚举要逐个候选建租约，几百个容器要几秒，
    ///    超时给到 30s；有缓存时第一次命中就返回，实际不会等满。
    static func resolvingCandidates(cachedPath: String, timeout: TimeInterval = 30) async -> [Found] {
        await withTaskGroup(of: [Found].self) { group in
            group.addTask {
                candidates(cachedPath: cachedPath, log: { DiagLog.append($0) })
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeout) * 1_000_000_000))
                DiagLog.append("resolve: 超时 \(timeout)s，放弃本机枚举")
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
    }

    // MARK: - 单个容器体检

    private static func probe(_ raw: String, method: String, log: (String) -> Void) -> Found? {
        let normalized = DirectWallpaperStore.canonicalContainer(raw)
        // ⚠️ 不再用路径字符串当门槛。iOS 27 上这份库的宿主不一定是 PosterBoard
        //    自己（可能是 WallpaperKit 或扩展容器），字符串判据会误杀真身。
        //    `canWriteInPlace` 已经是「建租约 + 看映射后的 store 在不在」，
        //    本身就很便宜，直接用它当唯一入口。
        let writable = DirectWallpaperStore.canWriteInPlace(containerPath: normalized)
        guard writable else {
            log("resolve: \(method) 没有壁纸库（或拿不到权限）\(normalized)")
            return nil
        }
        let kind = DirectWallpaperStore.storeKind(at: normalized)
        // ★ build290：不再「不是 live 就一票否决」。
        //
        //   旧判据（必须有 SQLite / GalleryCache / 画廊索引）本质上是在赌
        //   系统内部的目录布局一成不变。新系统一旦换了文件名或挪了位置，
        //   `storeKind` 就一律返回 .none/mirrorOnly —— 明明权限拿到了、
        //   目录也确实存在，却因为「我看不懂它」被判成「没有容器」，
        //   界面只剩一句「缺少 PosterBoard 容器路径」。
        //   现在改成：写得动 + 目录在，就算候选；kind 只影响排序
        //   （live 优先），不再当门槛。真写不进去时还有写入探针兜底。
        if kind != .live {
            log("resolve: \(method) -> \(normalized) kind=\(describe(kind))，先收作候选（排序靠后）")
        }
        let generation = DirectWallpaperStore.detectGeneration(containerPath: normalized)
            ?? WallpaperInjectionPlanner.defaultGeneration(for: WallpaperInjectionPlanner.systemMajor)
        return Found(
            path: normalized,
            method: method,
            kind: kind,
            lastTouched: storeLastTouched(at: normalized),
            descriptorCount: galleryDescriptorCount(at: normalized, generation: generation),
            generation: generation
        )
    }

    /// 壁纸库「最近被动过」的证据：SQLite/-wal、画廊索引、GalleryCache 里最新的 mtime。
    /// 只往下看两层（store → `<gen>/` → 其直接子项），**不要**用递归 enumerator：
    /// 递归会先把成千上万个描述符文件遍历一遍，超时窗口内根本摸不到索引文件。
    private static func storeLastTouched(at containerPath: String) -> Date? {
        let fm = FileManager.default
        // ⚠️ 不在这里重复 grantAccess：调用前 `canWriteInPlace` 已经建好租约，
        //    再对更深的路径要一次权限会把租约换到那一层，后面的映射全乱。
        let store = DirectWallpaperStore.storeURL(containerPath: containerPath)

        var newest: Date?
        func note(_ url: URL) {
            let name = url.lastPathComponent
            guard name.contains("PosterExtensionDataStore")
                || name.hasSuffix("-gallery-index.json")
                || name.hasSuffix("-switcher-index.json")
                || name == "GalleryCache" else { return }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let date, date > (newest ?? .distantPast) { newest = date }
        }

        // store 根下可能直接放着索引；再看每个 `<gen>/` 目录及其直接子项。
        if let topLevel = try? fm.contentsOfDirectory(
            at: store, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in topLevel {
                note(url)
                guard Int(url.lastPathComponent) != nil else { continue }
                if let inside = try? fm.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) {
                    inside.forEach { note($0) }
                }
            }
        }
        return newest
    }

    private static func galleryDescriptorCount(at containerPath: String, generation: Int) -> Int {
        let dir = DirectWallpaperStore.descriptorsURL(
            containerPath: containerPath,
            generation: generation,
            extensionID: galleryExtension
        )
        // 同上：租约已经建在容器上，这一层直接读就行。
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.count ?? 0
    }

    private static func describe(_ kind: DirectWallpaperStore.PosterStoreKind) -> String {
        switch kind {
        case .live: return "live(有索引)"
        case .mirrorOnly: return "mirror(无索引)"
        case .none: return "empty"
        }
    }

    // MARK: - 途径 2：inode 枚举（kamui 的 bq_list / worse_query 的 pathleak）

    /// 沙盒**不允许** `readdir` 别人的容器目录 —— `contentsOfDirectory(atPath:
    /// "/var/mobile/Containers/Data/Application")` 一律 EPERM。旧版就是栽在这：
    /// 日志里那句 `resolve: metadata-scan 读不到 /var/mobile/Containers/Data/Application`。
    ///
    /// kamui 的解法是绕过目录读权限：`statfs` 拿 fsid，然后 `fsgetpath` 按 inode
    /// 反查路径，只保留目标目录的直接子项。这里原样照搬（`MCM27ListChildren`）。
    /// 拿到候选后再逐个「建租约 → 看映射后的 store 目录在不在」，和
    /// `bq_is_pb_container` 一个路子。
    ///
    /// 代价：每个候选要换一次 symlink（约几毫秒）。全机几百个容器，
    /// 第一次扫要几秒；扫到之后由调用方缓存，后续直接命中。
    private static let scanRoots = [
        "/var/mobile/Containers/Data/Application",
        "/var/mobile/Containers/Data/InternalDaemon",
        "/var/mobile/Containers/Data/PluginKitPlugin",
        "/var/containers/Data/System",
        "/var/mobile/Containers/Shared/AppGroup",
        "/var/containers/Shared/SystemGroup",
    ]

    /// ★ build282：任何通道下都要有硬预算。
    ///
    /// build278 只给「hotd0g 已经 activate 过」的情形设了预算，判据还挂在
    /// `WallpaperChannelRouter.active` 上 —— 而这个标记只有**导入调度器**
    /// 跑起来之后才有值。自检页、冷启动、第一次导入之前它恒为 nil，于是
    /// 退化成「400 个候选 / 无期限」：每个候选一次 `canWriteInPlace`，
    /// hotd0g 不可用时要串行撞 photos(5s) + fid(8s) + bookmark(8s)，
    /// 400 × 21s 根本跑不完 —— 外层的 40s 超时只是**放弃返回值**，
    /// 工作线程还在后台继续跑，界面就一直是「正在检测」。
    ///
    /// 真机对照：iPhone 15 因为先导入过（active 已是 hotd0g）所以秒过，
    /// iPhone 11 从没导入过就一直转圈 —— 这就是两台机器的差别。
    private static let scanBudget: TimeInterval = 12
    private static let maxScanCandidates = 120

    /// hotd0g 就位时更紧的预算（每个候选都是一次真实 XPC，不能多试）。
    private static let hotd0gScanBudget: TimeInterval = 6
    private static let hotd0gMaxCandidates = 60

    private static func viaMetadataScan(log: (String) -> Void) -> [String] {
        var hits: [String] = []
        var seen = Set<String>()
        var tried = 0
        let started = Date()
        // ★ build282：判据从「调度器 active」换成「进程内 hotd0g 真的就位」。
        let hotd0gActive = Hotd0g.hotd0gReady
        let deadline = started.addingTimeInterval(hotd0gActive ? hotd0gScanBudget : scanBudget)
        let limit = hotd0gActive ? hotd0gMaxCandidates : maxScanCandidates

        // ★ build282：扫描前先确认「列别人容器目录」这件事本身就成立。
        //   拿不到 `Containers/Data` 的扩展时，`MCM27.listChildren` 一律返回空，
        //   下面每个候选的 `canWriteInPlace` 只会白撞一轮 XPC 超时。
        //   这一步是毫秒级判定，能直接省掉整轮空转。
        let dataRoot = Hotd0g.containersDataRoot
        let canList = Hotd0g.hasGranted(dataRoot)
            || FileManager.default.isReadableFile(atPath: dataRoot)
        guard canList else {
            log("resolve: inode-scan 跳过 —— 还拿不到 \(dataRoot) 的读权限"
                + "（这一步必须先有 hotd0g 扩展，否则每个候选都是空撞 20 秒超时）")
            return []
        }

        for root in scanRoots {
            if tried >= limit || Date() > deadline { break }
            let children = MCM27.listChildren(of: root)
            if children.isEmpty {
                log("resolve: inode-scan \(root) 没有子项")
                continue
            }
            log("resolve: inode-scan \(root) 枚举到 \(children.count) 个条目")
            for child in children.sorted() {
                if tried >= limit || Date() > deadline { break }
                guard seen.insert(child).inserted else { continue }
                tried += 1
                guard DirectWallpaperStore.canWriteInPlace(containerPath: child) else { continue }
                hits.append(child)
                log("resolve: inode-scan 命中带壁纸库的容器 -> \(child)")
            }
        }

        let cost = String(format: "%.1f", Date().timeIntervalSince(started))
        if hits.isEmpty {
            log("resolve: inode-scan 试了 \(tried) 个候选"
                + "（预算 \(Int(limit)) 个 / \(String(format: "%.0f", hotd0gActive ? hotd0gScanBudget : scanBudget))s），"
                + "没找到带 PRBPosterExtensionDataStore 的容器（耗时 \(cost)s）")
        } else {
            log("resolve: inode-scan 认出 \(hits.count) 份带壁纸库的容器（试了 \(tried) 个，耗时 \(cost)s）")
        }
        return hits
    }

    // MARK: - 途径 3：LaunchServices

    /// ★ build254：用 hotd0g 拿到的容器读写权限，按 `metadata.plist` 里的
    /// `MCMMetadataIdentifier` 直接找 `com.apple.PosterBoard` 的 app-data 容器。
    ///
    /// 为什么不继续靠 containermanagerd / inode 枚举：那两条都是旧沙盒逃逸的配套
    /// 能力，hotd0g 一旦生效，列目录本身就是最便宜、最不容易被系统改坏的方式。
    /// 没拿到扩展时直接返回空数组，不影响原来的四条途径。
    private static func viaHotd0g(log: (String) -> Void) -> [String] {
        let apps = "/private/var/mobile/Containers/Data/Application"
        // ★ build278：判据从「记录里有这个根」放宽到「文件系统实测能读」。
        //   `hasGranted` 还要求 grantedRoots 里有一条前缀 —— 但扩展是按父目录
        //   （Containers/Data）签下来的，父目录在记录里、子目录不在，会被误判成没权限，
        //   于是这条最快的定位途径被跳过，退到 inode 全盘扫描（几百个候选 × 一次 XPC），
        //   30 秒必然超时。这里直接问文件系统：能 list 就用。
        let readable = Hotd0g.hasGranted(apps)
            || FileManager.default.isReadableFile(atPath: apps)
        guard readable else {
            log("resolve: hotd0g 拿不到 \(apps) 的读权限（这条快路跳过）")
            return []
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: apps) else {
            log("resolve: hotd0g 能签扩展但列不出 \(apps)")
            return []
        }
        var out: [String] = []
        for name in names {
            let dir = apps + "/" + name
            let meta = dir + "/.com.apple.mobile_container_manager.metadata.plist"
            guard let data = FileManager.default.contents(atPath: meta),
                  let plist = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil) as? [String: Any],
                  let ident = plist["MCMMetadataIdentifier"] as? String,
                  ident == posterBoardBundleID
            else { continue }
            out.append(dir)
        }
        log("resolve: hotd0g 扫到 \(names.count) 个 App 容器，其中 PosterBoard \(out.count) 个")
        return out
    }

    // MARK: - 途径 1.6：免权限 store 扫描（build290）

    /// 全卷 `fsgetpath` 反查，只留以 `PRBPosterExtensionDataStore` 结尾的路径，
    /// 再把每条的容器根（`/Library/` 之前那一段）交回去。
    ///
    /// 为什么这一步**不需要**任何权限：
    ///   `fsgetpath(fsid, inode)` 是「我告诉你 inode，你告诉我路径」，
    ///   内核不检查调用方对目标目录有没有读权限 —— kamui 的 bq_list、
    ///   worse_query 的 pathleak 用的都是它。沙盒能挡住 `readdir`，
    ///   挡不住这条。
    ///
    /// 代价：要按 inode 逐个问。iOS 上 inode 号并不连续，worst case 要问到
    /// 上百万；实测一次 1–4 秒，命中够了就提前收敛（maxResults）。
    /// 结果由 `candidates` 的 30 秒缓存兜住，不会每点一次都重扫。
    private static let storeScanMaxInode: UInt64 = 1_000_000

    private static func viaStoreInodeScan(log: (String) -> Void) -> [String] {
        let started = Date()
        let result = MCM27.scanPaths(
            rootPrefix: "/private/var/mobile/Containers",
            suffix: "PRBPosterExtensionDataStore",
            maxInode: storeScanMaxInode,
            maxResults: 32
        )
        let cost = String(format: "%.1f", Date().timeIntervalSince(started))
        guard result.rc == 0 else {
            log("resolve: store-scan 失败 rc=\(result.rc) errno=\(result.errnoCode)（耗时 \(cost)s）")
            return []
        }

        var out: [String] = []
        var seen = Set<String>()
        for item in result.paths {
            var path = item
            if path.hasPrefix("/var/") { path = "/private" + path }
            // 容器根 = 最后一个 `/Library/` 之前的部分。
            // 布局再怎么变，「壁纸库在容器里的 Library 下」这一条没变过。
            guard let cut = path.range(of: "/Library/", options: .backwards) else { continue }
            let container = String(path[path.startIndex..<cut.lowerBound])
            guard !container.isEmpty, seen.insert(container).inserted else { continue }
            out.append(container)
        }
        if out.isEmpty {
            log("resolve: store-scan 扫了 \(result.scanned) 个 inode、命中 \(result.hits) 条路径，"
                + "但没拼出容器根（耗时 \(cost)s）")
        } else {
            log("resolve: store-scan 命中 \(out.count) 个容器（扫 \(result.scanned) 个 inode，"
                + "命中 \(result.hits) 条路径，耗时 \(cost)s）")
        }
        return out
    }

    // MARK: - 途径 3：LaunchServices

    /// `LSApplicationWorkspace` / `LSApplicationProxy` 的容器 URL。
    /// 全部按字符串取 selector，拿不到就安静返回 nil（不同 iOS 上实现不一致）。
    private static func viaLaunchServices(log: (String) -> Void) -> String? {        guard let workspaceClass = NSClassFromString("LSApplicationWorkspace") else {
            log("resolve: launchservices 没有 LSApplicationWorkspace")
            return nil
        }
        let workspaceType = workspaceClass as AnyObject
        let workspaceSelector = NSSelectorFromString("defaultWorkspace")
        guard workspaceType.responds(to: workspaceSelector),
              let workspace = workspaceType.perform(workspaceSelector)?.takeUnretainedValue() as? NSObject
        else {
            log("resolve: launchservices 拿不到 defaultWorkspace")
            return nil
        }

        let proxySelector = NSSelectorFromString("applicationProxyForIdentifier:")
        guard workspace.responds(to: proxySelector),
              let proxy = workspace.perform(proxySelector, with: posterBoardBundleID)?
                .takeUnretainedValue() as? NSObject else {
            log("resolve: launchservices 拿不到 PosterBoard 的 proxy")
            return nil
        }

        // 只用确定返回 NSURL 的两个选择子。`container` 在部分版本上返回结构体/标量，
        // `perform` 之后 `takeUnretainedValue` 会把它当对象解引用 —— 直接闪退。
        for name in ["dataContainerURL", "containerURL"] {
            let selector = NSSelectorFromString(name)
            guard proxy.responds(to: selector) else { continue }
            guard let value = proxy.perform(selector)?.takeUnretainedValue() else { continue }
            if let url = value as? URL, !url.path.isEmpty { return url.path }
            if let url = value as? NSURL, let path = url.path, !path.isEmpty { return path }
            if let string = value as? String, string.hasPrefix("/") { return string }
            if let object = value as? NSObject,
               object.responds(to: NSSelectorFromString("path")),
               let path = object.perform(NSSelectorFromString("path"))?.takeUnretainedValue() as? String {
                return path
            }
        }
        log("resolve: launchservices proxy 上没有容器 URL")
        return nil
    }
}
