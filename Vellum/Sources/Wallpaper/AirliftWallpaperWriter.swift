//
//  AirliftWallpaperWriter.swift
//  Vellum
//
//  fix40：壁纸导入改走「探针同款」的 AirTraffic（airlift）写入链路。
//
//  背景（fix38 探针在 iOS 27.2 上全绿，但旧导入转完菊花、合集里没有卡片）：
//  探针证明的三件事都是**单层、扁平**的形状：
//    ① al_exploit_run(target)          —— 往一个目录写 canary 并**回读**
//    ② al_exploit_inject_folder(...)   —— 新建目录 + 写入一个扁平目录
//    ③ al_exploit_write_dir(...)       —— 往已存在目录覆盖同名文件
//
//  旧导入只做了一件事：对着一棵**深目录**做一次 al_exploit_inject_folder。
//  AirTraffic 的文件搬运本身是扁平的（write_dir 只搬 source_dir 里的文件），
//  深目录没被完整展开时，PosterBoard 看到的是一个缺 versions/0/contents 的
//  残缺描述符 —— 文件写进去了，系统不认，合集里当然不出现卡片。
//
//  fix40 的形状（每一步的 rc 都进回执）：
//    ① 通道自检 canary（与探针完全同目标，判定 atc 还活着）
//    ② **容器可达 canary**（新增：判定 atc 能不能写进 PosterBoard 容器）
//    ③ 逐层注入（每一层一个扁平目录 = 探针 ② 的最小同形）
//    ④ 逐层覆盖（write_dir = 探针 ③ 的同形）
//    ⑤ 壁纸库 canary（落在 provider 层，判定壁纸库路径真能落盘；
//       刻意不落在 descriptors 里 —— 那是被系统枚举成壁纸条目的目录，
//       airlift 删不掉文件，在里面留野文件有可能把合集页搞挂）
//
//  ⚠️ AirTraffic 没有读取原语，rc==0 只代表 atc 接受了这次同步，不代表真落盘
//  （27.x 有「协议层成功但没真落盘」的前科）。只有 ① ② ⑤ 三个 canary 带回读，
//  它们的 rc 才是硬证据。所以这里**不谎报成功**：每一步的 rc 都进回执，
//  报告落盘给测试者回传，最终由人在「设置 › 墙纸 › 合集」里肉眼确认。
//

import Foundation
import AirliftFFI

// MARK: - canary 判决

/// fix44：一条 canary 的真实结论。
///
/// 之前的代码（以及 fix38 探针）只看 `rc == 0` 就报绿 ——
/// 2026-10-31 在 iOS 27.2 上抓到的反例：
///
///   rc=0，但 JSON 自己写着
///   `"ok": false, "newFileWrite": "not-confirmed",
///    "exportRead": "not-confirmed", "exactBytesRecovered": false`
///
/// 同一个目标 `/var/mobile/Library/Caches`、同一段代码，在 27.0.1 上是
/// `ok:true / confirmed / confirmed / true`。⇒ **rc 不是判据，ok 才是。**
struct AirliftCanaryVerdict {
    let rc: Int
    let ok: Bool
    let newFileWrite: String
    let exportRead: String
    let exact: Bool
    let detail: String

    /// 硬证据：atc 说成功 **且** 回读确认。
    /// 拿不到 JSON / 老版本没有 `newFileWrite` 字段时，退回只看 ok（再退只看 rc）。
    var confirmed: Bool {
        guard rc == 0 else { return false }
        if newFileWrite == "unknown" { return ok }
        return ok && (newFileWrite == "confirmed" || exact)
    }

    var summary: String {
        "rc=\(rc) ok=\(ok) write=\(newFileWrite) read=\(exportRead) exact=\(exact)"
    }
}

// MARK: - 回执

/// 一次写入里的单个步骤。rc = FFI 返回码（0 = atc 接受了这次同步）。
struct AirliftWriteStep: Identifiable {
    let id = UUID()
    let title: String
    let rc: Int
    let ok: Bool
    /// 这条 rc 是「带回读验证的硬证据」还是「只有协议层接受」。
    let verified: Bool
    let detail: String
    /// fix43：这一步花了多少毫秒。airlift 每搬一个目录就是一次完整的
    /// AFC 暂存 + Books/atc 同步提交（~3 秒），所以「慢」的时间都花在这些步骤上。
    let ms: Int

    init(title: String, rc: Int, ok: Bool, verified: Bool = false, detail: String = "", ms: Int = 0) {
        self.title = title
        self.rc = rc
        self.ok = ok
        self.verified = verified
        self.detail = detail
        self.ms = ms
    }

    /// 这一步的耗时（秒，一位小数）。
    var seconds: Double { Double(ms) / 1000.0 }
}

/// 一次壁纸导入写入的完整回执。
struct AirliftWriteReport {
    /// fix47：这一份回执写的是哪件事（wallpaper / cards / keyboard）。
    /// 卡面和密码键盘复用壁纸那套判据，界面和 JSON 都要能分清是谁的回执。
    var subject: String = "wallpaper"
    var containerPath: String = ""
    var generation: Int = 0
    var extensionID: String = ""
    var bucket: String = "descriptors"
    var destName: String = ""
    var steps: [AirliftWriteStep] = []
    var dirsPlanned: Int = 0
    var filesPlanned: Int = 0
    /// ① 通道自检通过（atc 还活着）。
    var channelAlive: Bool = false
    /// ② 容器可达 —— atc 能写进 PosterBoard 的容器。
    var containerReachable: Bool = false
    /// ⑤ 壁纸库目录 canary 通过 —— 这一层真能落盘。
    var libraryWritable: Bool = false
    /// fix42：这一轮实际写到的落点（桶/UUID 短码），一条一行。
    var targets: [String] = []
    /// fix42：已经通过隧道请求过重启桌面（Diagnostics Relay）。
    var respringRequested: Bool = false
    /// fix42：重启请求的返回码（0 = 已被系统接受）。
    var respringRC: Int = -1
    /// fix42：重启之后抓到的 PosterBoard / PosterKit 相关系统日志。
    var syslogLines: [String] = []
    /// fix43：整轮写入花了多少毫秒。
    var elapsedMS: Int = 0
    /// fix43：整轮一共走了多少步（每次 airlift 搬运算一步）。
    var stepCount: Int { steps.count }
    /// fix44：地面真值探针 —— 往 `/var/mobile/Media` 写的小文件名。
    /// 那头电脑侧用 AFC 能直接看到，**写没写进去一验就知**。
    var groundTruthFile: String = ""
    /// fix44：地面真值探针的 rc（0 = atc 接受了这次同步）。
    var groundTruthRC: Int = -1
    /// fix45：三个落点各自的结果（Media 根 / Books / DCIM）。
    var groundTruthResults: [String] = []
    /// fix44：三条 canary 的原始结论（rc 之外的真相）。
    var canaryVerdicts: [String] = []
    /// fix45：airlift 核自己的日志（只挑同步/写入相关）。
    var airliftLog: [String] = []

    var failedSteps: [AirliftWriteStep] { steps.filter { !$0.ok } }

    /// 所有步骤都返回 0。注意：这**不等于**壁纸一定出现（协议层接受 ≠ 真落盘）。
    var allStepsOK: Bool { !steps.isEmpty && failedSteps.isEmpty }

    /// 带回读验证的硬证据条数（canary）。
    var verifiedSteps: [AirliftWriteStep] { steps.filter { $0.verified } }

    /// 三条 canary 全过 = 「写进去了」的硬证据。
    /// ⚠️ 仍然**不等于**系统收录了这张壁纸（没有读原语读不了画廊索引）。
    var writeConfirmed: Bool { channelAlive && containerReachable && libraryWritable }

    var plainText: String {
        var lines: [String] = []
        lines.append("事项：\(subject)")
        lines.append("容器：\(containerPath)")
        lines.append("generation：\(generation)　扩展：\(extensionID)　桶：\(bucket)")
        lines.append("描述符：\(destName)")
        lines.append("通道自检：\(channelAlive ? "通" : "不通")　容器可达：\(containerReachable ? "能" : "不能")　壁纸库可写：\(libraryWritable ? "能" : "不能")")
        if !groundTruthResults.isEmpty {
            lines.append("地面真值探针（电脑侧 AFC 能直接看）：")
            for r in groundTruthResults {
                lines.append("　\(r)")
            }
            lines.append("　能找到文件 = airlift 真的写进去了；找不到 = 这个系统上写不动。")
        }
        if !canaryVerdicts.isEmpty {
            lines.append("canary 原始结论：")
            for v in canaryVerdicts {
                lines.append("　\(v)")
            }
        }
        lines.append("计划写入：\(dirsPlanned) 个目录 / \(filesPlanned) 个文件")
        if elapsedMS > 0 {
            lines.append("用时：\(String(format: "%.1f", Double(elapsedMS) / 1000)) 秒 / \(stepCount) 步（airlift 每搬一个目录就是一次完整同步提交）")
        }
        if !targets.isEmpty {
            lines.append("落点：\(targets.joined(separator: "、"))")
        }
        lines.append("重启桌面：\(respringRequested ? "已请求（rc=\(respringRC)）" : "未请求")")
        lines.append("")
        for step in steps {
            let mark = step.verified ? "OK✔" : (step.ok ? "OK  " : "FAIL")
            let cost = step.ms > 0 ? "　\(String(format: "%.1fs", step.seconds))" : ""
            lines.append("[\(mark)] \(step.title)　rc=\(step.rc)\(step.verified ? "（带回读）" : "")\(cost)")
            if !step.detail.isEmpty {
                lines.append("        \(step.detail)")
            }
        }
        lines.append("")
        if allStepsOK {
            lines.append("所有写入步骤都被 atc 接受（rc=0）。带✔的三条带回读，是落盘硬证据。")
        } else {
            lines.append("有步骤返回非 0，写入很可能没落盘。详见上面每条 rc。")
        }
        lines.append("AirTraffic 没有读取原语：rc=0 只代表 atc 接受了这次同步。请到「设置 › 墙纸 › 合集」确认卡片是否出现。")
        if !syslogLines.isEmpty {
            lines.append("")
            lines.append("—— 重启后系统日志（PosterBoard / PosterKit 相关）——")
            for line in syslogLines {
                lines.append(line)
            }
        }
        if !airliftLog.isEmpty {
            lines.append("")
            lines.append("—— airlift 核自己的日志（同步/写入相关，共 \(airliftLog.count) 行）——")
            for line in airliftLog.suffix(120) {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 落盘用的 JSON（测试者回传用）。
    func jsonData() -> Data? {
        let iso = ISO8601DateFormatter()
        let payload: [String: Any] = [
            "subject": subject,
            "container": containerPath,
            "generation": generation,
            "extension": extensionID,
            "bucket": bucket,
            "descriptor": destName,
            "channelAlive": channelAlive,
            "containerReachable": containerReachable,
            "libraryWritable": libraryWritable,
            "dirsPlanned": dirsPlanned,
            "filesPlanned": filesPlanned,
            "allStepsOK": allStepsOK,
            "elapsedMS": elapsedMS,
            "stepCount": stepCount,
            "groundTruthFile": groundTruthFile,
            "groundTruthRC": groundTruthRC,
            "groundTruthResults": groundTruthResults,
            "canaryVerdicts": canaryVerdicts,
            "airliftLog": airliftLog,
            "targets": targets,
            "respringRequested": respringRequested,
            "respringRC": respringRC,
            "syslog": syslogLines,
            "at": iso.string(from: Date()),
            "steps": steps.map { step -> [String: Any] in
                [
                    "title": step.title,
                    "rc": step.rc,
                    "ok": step.ok,
                    "verified": step.verified,
                    "ms": step.ms,
                    "detail": step.detail
                ]
            }
        ]
        return try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    }
}

// MARK: - 写入器

/// fix43：步进计数器 —— 让「慢」变得可见。
///
/// airlift 每搬一个目录就是一次完整的 AFC 暂存 + Books/atc 同步提交
/// （实测 ~3.4 秒），一个壁纸要 26 步 ⇒ 整轮一分多钟。
/// 这个计数器把「第几步 / 共几步」实时报给界面，
/// 不然用户看到 90 秒没动静只会以为卡死了。
final class AirliftStepTicker {
    private var done: Int = 0
    private var total: Int
    private let sink: (Int, Int) -> Void

    init(total: Int, sink: @escaping (Int, Int) -> Void) {
        self.total = max(1, total)
        self.sink = sink
    }

    /// 走完一步。返回 0～1 的进度。
    @discardableResult
    func tick() -> Double {
        done += 1
        let ratio = min(1.0, Double(done) / Double(total))
        sink(done, total)
        return ratio
    }
}

enum AirliftWallpaperWriter {

    /// 探针自检用的目标目录（与 fix38 探针完全一致）。
    static let canaryBaseDir = "/var/mobile/Library/Caches"

    /// 壁纸库在 PosterBoard 容器里的相对路径（与既有逻辑一致）。
    static let storeRelativePath = "Library/Application Support/PRBPosterExtensionDataStore"

    /// 建空目录用的隐藏标记文件（隐藏名：读壁纸库的代码一般会跳过点开头的文件）。
    private static let noopMarkerName = ".vellum_noop"

    // MARK: 本地目录清单

    /// 本地描述符树里的一层。
    struct Level {
        let relativePath: String   // "" 表示根，"versions/0" 这种用 / 连
        let name: String
        let url: URL
        let fileCount: Int
        let isRoot: Bool
    }

    /// 列出本地描述符目录的所有层（根在前，子目录按路径长度升序 ⇒ 父先于子）。
    /// 隐藏文件也要算进去（官方包里有 `.lock`），隐藏目录也照样枚举。
    static func localLevels(of root: URL) -> [Level] {
        let fm = FileManager.default
        var levels: [Level] = []

        let rootFileCount = fileCount(in: root)
        levels.append(Level(
            relativePath: "",
            name: root.lastPathComponent,
            url: root,
            fileCount: rootFileCount,
            isRoot: true
        ))

        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return levels }

        var dirs: [(rel: String, url: URL)] = []
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for case let url as URL in enumerator {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let rel = url.path.hasPrefix(prefix)
                ? String(url.path.dropFirst(prefix.count))
                : url.lastPathComponent
            if rel.isEmpty || rel == "." || rel == ".." { continue }
            dirs.append((rel: rel, url: url))
        }
        // 父目录路径一定比子目录短 ⇒ 长度升序即「父先于子」。
        dirs.sort { ($0.rel.count, $0.rel) < ($1.rel.count, $1.rel) }

        for dir in dirs {
            levels.append(Level(
                relativePath: dir.rel,
                name: (dir.rel as NSString).lastPathComponent,
                url: dir.url,
                fileCount: fileCount(in: dir.url),
                isRoot: false
            ))
        }
        return levels
    }

    private static func fileCount(in dir: URL) -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return 0 }
        var count = 0
        for name in names {
            var isDir: ObjCBool = false
            let path = dir.appendingPathComponent(name).path
            if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                count += 1
            }
        }
        return count
    }

    // MARK: 主流程

    /// 按探针的形状把一个描述符目录写进 PosterBoard 的壁纸库。
    /// 返回逐步回执；**不保证**壁纸一定被系统收录（通道没有回读原语）。
    @discardableResult
    static func writeDescriptor(
        pairingPath: String,
        containerPath: String,
        generationCandidates: [Int],
        extensionID: String,
        bucket: String,
        descriptorFolder: URL,
        destName: String,
        log: @escaping (String) -> Void,
        progress: ((Double) -> Void)? = nil
    ) async -> AirliftWriteReport {
        let started = Date()
        // fix45：接上 airlift 自己的日志，并只留这一轮的。
        AirliftLog.shared.install()
        AirliftLog.shared.reset()
        var report = await writeDescriptorImpl(
            pairingPath: pairingPath,
            containerPath: containerPath,
            generationCandidates: generationCandidates,
            extensionID: extensionID,
            bucket: bucket,
            descriptorFolder: descriptorFolder,
            destName: destName,
            log: log,
            progress: progress
        )
        report.elapsedMS = msSince(started)
        report.airliftLog = AirliftLog.shared.relevant()
        if let url = AirliftLog.shared.dumpToDocuments() {
            DiagLog.append("airlift: 日志 \(url.lastPathComponent)（\(report.airliftLog.count) 行）")
        }
        log("     整轮用时 \(String(format: "%.1f", Double(report.elapsedMS) / 1000)) 秒 / \(report.stepCount) 步")
        return report
    }

    /// 真正干活的实现（外层只负责计时）。
    private static func writeDescriptorImpl(
        pairingPath: String,
        containerPath: String,
        generationCandidates: [Int],
        extensionID: String,
        bucket: String,
        descriptorFolder: URL,
        destName: String,
        log: @escaping (String) -> Void,
        progress: ((Double) -> Void)?
    ) async -> AirliftWriteReport {
        var report = AirliftWriteReport()
        report.containerPath = containerPath
        report.extensionID = extensionID
        report.bucket = bucket
        report.destName = destName

        let levels = localLevels(of: descriptorFolder)
        report.dirsPlanned = levels.count
        report.filesPlanned = levels.reduce(0) { $0 + $1.fileCount }

        // fix43：步进计数。估计步数 = 3 个 canary + 1 次整棵注入
        //         + (层数-1) 次逐层注入 + 有文件的层数次覆盖。
        let estimatedSteps = 3 + 1 + max(0, levels.count - 1)
            + levels.filter { $0.fileCount > 0 }.count
        let ticker = AirliftStepTicker(total: estimatedSteps) { done, total in
            progress?(Double(done) / Double(total))
        }

        // ⓪ fix44/45：地面真值探针 —— 往**电脑侧 AFC 能直接读**的三个目录各写一个小文件。
        //    airlift 删不掉，所以文件名带随机串、内容是一行说明，留在 Media 里无害。
        //    三个落点一起探，是为了画出「27.2 到底还允许写哪里」的边界：
        //      · Media 根   → AFC 根目录能看
        //      · Books      → AFC /Books 能看
        //      · DCIM       → AFC /DCIM 能看
        //    如果 Books 里出现了而 Media 根没有，就说明 atc 被限死在 Books 目录。
        log("  ⓪ 地面真值探针（Media 根 / Books / DCIM）…")
        let gtToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let gtTargets: [(path: String, label: String)] = [
            ("/var/mobile/Media", "Media 根"),
            ("/var/mobile/Media/Books", "Books"),
            ("/var/mobile/Media/DCIM", "DCIM")
        ]
        for (index, t) in gtTargets.enumerated() {
            let name = ".vellum-ground-truth-\(gtToken)-\(index).txt"
            let gt = await groundTruthProbe(pairingPath: pairingPath, fileName: name, target: t.path)
            if index == 0 { report.groundTruthFile = name; report.groundTruthRC = gt.rc }
            report.groundTruthResults.append("\(t.label)（\(t.path)）→ \(name) rc=\(gt.rc)")
            log("     \(t.label) rc=\(gt.rc)　\(name)")
        }

        // ① 通道自检（探针同款目标）
        log("  ① 通道自检 canary（\(canaryBaseDir)）…")
        let t0 = Date()
        let channel = await canaryRun(pairing: pairingPath, target: canaryBaseDir)
        let ms = msSince(t0)
        // fix44：判据从 rc 改成 confirmed（rc=0 且回读确认）。
        report.channelAlive = channel.confirmed
        report.canaryVerdicts.append("① \(channel.summary)")
        report.steps.append(AirliftWriteStep(
            title: "① 通道自检 canary",
            rc: channel.rc,
            ok: channel.confirmed,
            verified: channel.confirmed,
            detail: "\(channel.summary)\n\(channel.detail)",
            ms: ms
        ))
        log("     \(channel.summary)（用时 \(String(format: "%.1f", Double(ms) / 1000)) 秒）")
        ticker.tick()
        guard channel.confirmed else {
            log("     通道没有真落盘（rc=\(channel.rc) 但回读没确认），后面的写入没有意义。")
            return report
        }

        // ② 容器可达 canary：**atc 能不能写进 PosterBoard 这个容器**。
        //    探针在自家 Caches 里全绿，只能证明 atc 活着，证明不了它能写进别的
        //    App 容器。这一步是「文件到底落没落盘」那一派的判决点。
        //    探针目标选容器的 Library/Caches —— 落在缓存区，不污染壁纸库。
        let reach = await containerReachability(
            pairingPath: pairingPath,
            containerPath: containerPath,
            report: &report,
            log: log,
            ticker: ticker
        )
        report.containerReachable = reach
        guard reach else {
            log("     atc 写不进 PosterBoard 容器 —— 这次导入不可能生效，先别转菊花。")
            return report
        }

        // ③ generation：按候选顺序真写。**每一代都要用 provider 层的带回读
        //    canary 证实**，不能只看整棵注入的 rc=0 ——
        //    协议层接受 ≠ 真落盘（27.x 有过「rc=0 但没落盘」的前科）。
        var ordered = generationCandidates
        if ordered.isEmpty { ordered = [61] }
        log("  ③ 逐层写入（generation 候选 \(ordered)）…")

        var wrote = false
        for (index, gen) in ordered.enumerated() {
            report.generation = gen
            let accepted = await writeInto(
                pairingPath: pairingPath,
                containerPath: containerPath,
                generation: gen,
                extensionID: extensionID,
                bucket: bucket,
                levels: levels,
                destName: destName,
                report: &report,
                log: log,
                ticker: ticker
            )
            if accepted {
                // ⑤ 壁纸库目录 canary：落在 `Extensions/<provider>`（桶的上一层），
                //    带回读 —— 「这一层真能落盘」的硬证据。
                //    ⚠️ 落点刻意不放在 descriptors/ 里：PosterBoard 会把那里的每个
                //    条目枚举成壁纸卡片，而 airlift 删不掉文件，留野文件有可能
                //    把合集页搞挂。上一层同样能证明壁纸库路径可写。
                //    ⚠️ 也不再退到桶目录去探 —— 那正是不能放探针的地方。
                let providerDir = "\(containerPath)/\(storeRelativePath)/\(gen)/Extensions/\(extensionID)"
                let t0 = Date()
                let probe = await canaryRun(pairing: pairingPath, target: providerDir)
                let ms = msSince(t0)
                report.steps.append(AirliftWriteStep(
                    title: "⑤ 壁纸库目录 canary（generation \(gen)）",
                    rc: probe.rc,
                    ok: probe.confirmed,
                    verified: probe.confirmed,
                    detail: "\(probe.summary)\n\(probe.detail)",
                    ms: ms
                ))
                report.canaryVerdicts.append("⑤ gen\(gen) \(probe.summary)")
                log("     provider 层 canary \(probe.summary)（用时 \(String(format: "%.1f", Double(ms) / 1000)) 秒）")
                ticker.tick()
                if probe.confirmed {
                    report.libraryWritable = true
                    wrote = true
                    break
                }
                log("     generation \(gen) 的写入没被带回读证实，换下一个候选…")
                continue
            }
            if index == ordered.count - 1 { break }
            log("     generation \(gen) 写不进去，换下一个候选…")
        }

        guard wrote else {
            log("     所有 generation 候选都没写进去（见回执里的 rc）。")
            return report
        }

        report.targets.append("\(bucket)/\(String(destName.prefix(8)))")
        return report
    }

    // MARK: 容器可达性

    /// fix44：地面真值探针。
    ///
    /// 往 `/var/mobile/Media`（**电脑侧 AFC 能直接读的目录**）写一个小文件。
    /// airlift 自己的 canary 说 `ok:false` 时，到底是「写失败」还是「回读失败」，
    /// 光看手机侧分不清；这一枚写在电脑能看的地方，插上线一看就知道。
    /// 文件名带随机串，内容写明用途；写进去之后电脑侧顺手就能删。
    @discardableResult
    static func groundTruthProbe(pairingPath: String, fileName: String, target: String) async -> (rc: Int, detail: String) {
        let stage = FileManager.default.temporaryDirectory
            .appendingPathComponent("vellum_gt_\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            let body = """
            vellum ground-truth probe
            written at \(ISO8601DateFormatter().string(from: Date()))
            target: \(target)
            if you can read this from a PC, airlift writes DO land on this iOS.

            """
            try Data(body.utf8).write(to: stage.appendingPathComponent(fileName))
        } catch {
            return (-1, "本地暂存失败：\(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: stage) }
        return await writeDir(pairingPath: pairingPath, source: stage.path, target: target)
    }

    /// 判定 atc 能不能写进 PosterBoard 的容器。
    /// 先试 `<container>/Library/Caches`（缓存区，落在那儿最无害），
    /// 不行再试 `<container>/Library`（容器里一定有）。
    private static func containerReachability(
        pairingPath: String,
        containerPath: String,
        report: inout AirliftWriteReport,
        log: @escaping (String) -> Void,
        ticker: AirliftStepTicker
    ) async -> Bool {
        let targets = [
            ("\(containerPath)/Library/Caches", "Library/Caches"),
            ("\(containerPath)/Library", "Library"),
            ("\(containerPath)", "容器根")
        ]
        for (path, label) in targets {
            let t0 = Date()
            let probe = await canaryRun(pairing: pairingPath, target: path)
            let ms = msSince(t0)
            report.steps.append(AirliftWriteStep(
                title: "② 容器可达 canary（\(label)）",
                rc: probe.rc,
                ok: probe.confirmed,
                verified: probe.confirmed,
                detail: "\(probe.summary)\n\(probe.detail)",
                ms: ms
            ))
            report.canaryVerdicts.append("② \(label) \(probe.summary)")
            ticker.tick()
            if probe.confirmed {
                log("     容器可达：\(label) \(probe.summary)（用时 \(String(format: "%.1f", Double(ms) / 1000)) 秒）")
                return true
            }
            log("     容器不可达：\(label) \(probe.summary)（用时 \(String(format: "%.1f", Double(ms) / 1000)) 秒，试下一个）")
        }
        return false
    }

    // MARK: 单个 generation 的写入

    /// 把描述符写进指定 generation。成功返回 true。
    private static func writeInto(
        pairingPath: String,
        containerPath: String,
        generation: Int,
        extensionID: String,
        bucket: String,
        levels: [Level],
        destName: String,
        report: inout AirliftWriteReport,
        log: @escaping (String) -> Void,
        ticker: AirliftStepTicker
    ) async -> Bool {
        let extDir = "\(containerPath)/\(storeRelativePath)/\(generation)/Extensions/\(extensionID)"
        let bucketDir = "\(extDir)/\(bucket)"
        let descriptorDir = "\(bucketDir)/\(destName)"

        // 整棵注入。落点目录本来就在（官方包里 CollectionsPoster/descriptors 一直存在），
        // 所以先直接试，**不要**预先建目录 —— 建目录会在壁纸库里留标记文件。
        log("     整棵注入 \(destName)…")
        let t0 = Date()
        var whole = await injectFolder(
            pairingPath: pairingPath,
            source: levels[0].url.path,
            parent: bucketDir,
            name: destName
        )
        var wholeMS = msSince(t0)
        report.steps.append(AirliftWriteStep(
            title: "④ 整棵注入 \(destName)",
            rc: whole.rc,
            ok: whole.rc == 0,
            detail: whole.detail,
            ms: wholeMS
        ))
        log("     rc=\(whole.rc)（用时 \(String(format: "%.1f", Double(wholeMS) / 1000)) 秒）")
        ticker.tick()

        if whole.rc != 0 {
            // 落点目录可能不存在（换扩展 ID 时才会这样）。把整条父链建出来再试一次。
            log("     落点目录可能不存在，建目录后重试…")
            let ensured = await ensureDirectoryChain(
                pairingPath: pairingPath,
                containerPath: containerPath,
                generation: generation,
                extensionID: extensionID,
                bucket: bucket,
                report: &report,
                log: log
            )
            if ensured {
                let t1 = Date()
                whole = await injectFolder(
                    pairingPath: pairingPath,
                    source: levels[0].url.path,
                    parent: bucketDir,
                    name: destName
                )
                wholeMS = msSince(t1)
                report.steps.append(AirliftWriteStep(
                    title: "④ 整棵注入 \(destName)（建目录后重试）",
                    rc: whole.rc,
                    ok: whole.rc == 0,
                    detail: whole.detail,
                    ms: wholeMS
                ))
                log("     rc=\(whole.rc)（用时 \(String(format: "%.1f", Double(wholeMS) / 1000)) 秒）")
                ticker.tick()
            }
        }

        // 逐层注入：每层一个扁平目录，和探针 ② 完全同形。
        log("     逐层注入（\(max(0, levels.count - 1)) 层）…")
        var allLevelsOK = (whole.rc == 0)
        for level in levels where !level.isRoot {
            let remoteParent = remoteParentPath(for: level, descriptorDir: descriptorDir)
            let t0 = Date()
            let result = await injectFolder(
                pairingPath: pairingPath,
                source: level.url.path,
                parent: remoteParent,
                name: level.name
            )
            let ms = msSince(t0)
            report.steps.append(AirliftWriteStep(
                title: "④ 注入层 \(level.relativePath)",
                rc: result.rc,
                ok: result.rc == 0,
                detail: result.detail,
                ms: ms
            ))
            ticker.tick()
            if result.rc != 0 {
                allLevelsOK = false
                log("     ✗ \(level.relativePath) rc=\(result.rc)（用时 \(String(format: "%.1f", Double(ms) / 1000)) 秒）")
            }
        }

        if !allLevelsOK {
            log("     ⚠️ 有层级没写进去（见回执），描述符可能不完整。")
        }

        // 逐层覆盖文件（探针 ③ 的形状：往已存在目录覆盖同名文件）。
        log("     逐层覆盖文件…")
        for level in levels where level.fileCount > 0 {
            let remote = remotePath(for: level, descriptorDir: descriptorDir)
            let t0 = Date()
            let result = await writeDir(
                pairingPath: pairingPath,
                source: level.url.path,
                target: remote
            )
            let ms = msSince(t0)
            report.steps.append(AirliftWriteStep(
                title: "④ 覆盖 \(level.relativePath.isEmpty ? "根目录" : level.relativePath)（\(level.fileCount) 个文件）",
                rc: result.rc,
                ok: result.rc == 0,
                detail: result.detail,
                ms: ms
            ))
            ticker.tick()
            if result.rc != 0 {
                allLevelsOK = false
                log("     ✗ 覆盖 \(level.relativePath.isEmpty ? "根目录" : level.relativePath) rc=\(result.rc)（用时 \(String(format: "%.1f", Double(ms) / 1000)) 秒）")
            }
        }

        // 「这次写入被 atc 接受」的判据只有整棵注入那一脚；
        // 逐层的成败各自记在回执里，不拿它去换 generation（换一次就多一份垃圾）。
        return whole.rc == 0
    }

    /// 某层的远端路径。
    private static func remotePath(for level: Level, descriptorDir: String) -> String {
        level.relativePath.isEmpty ? descriptorDir : "\(descriptorDir)/\(level.relativePath)"
    }

    /// 某层的远端父目录路径。
    private static func remoteParentPath(for level: Level, descriptorDir: String) -> String {
        let parent = (level.relativePath as NSString).deletingLastPathComponent
        return parent.isEmpty ? descriptorDir : "\(descriptorDir)/\(parent)"
    }

    /// 把落点的父链补齐：`<gen>/Extensions` → `<gen>/Extensions/<ext>` → `…/<bucket>`。
    /// 每层用探针 ② 的形状注入一个只带隐藏标记的扁平目录。
    /// ⚠️ 这会在壁纸库里留下 `.vellum_noop` 标记文件（airlift 不能删），
    /// 所以只在整棵注入失败后才走这条路。
    private static func ensureDirectoryChain(
        pairingPath: String,
        containerPath: String,
        generation: Int,
        extensionID: String,
        bucket: String,
        report: inout AirliftWriteReport,
        log: @escaping (String) -> Void
    ) async -> Bool {
        let genDir = "\(containerPath)/\(storeRelativePath)/\(generation)"
        let chain: [(parent: String, name: String)] = [
            (genDir, "Extensions"),
            ("\(genDir)/Extensions", extensionID),
            ("\(genDir)/Extensions/\(extensionID)", bucket)
        ]
        for item in chain {
            let ok = await ensureDirectory(
                pairingPath: pairingPath,
                parent: item.parent,
                name: item.name,
                report: &report,
                log: log
            )
            if !ok {
                log("     建目录 \(item.name) 失败。")
                return false
            }
        }
        return true
    }

    /// 确保远端目录存在：注入一个只带隐藏标记的扁平目录把它建出来。
    private static func ensureDirectory(
        pairingPath: String,
        parent: String,
        name: String,
        report: inout AirliftWriteReport,
        log: @escaping (String) -> Void
    ) async -> Bool {
        // 建目录：注入一个扁平目录（探针 ② 同形）。
        let started = Date()
        let stage = FileManager.default.temporaryDirectory
            .appendingPathComponent("vellum_mkdir_\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            let marker = stage.appendingPathComponent(noopMarkerName)
            try Data("vellum\n".utf8).write(to: marker)
        } catch {
            report.steps.append(AirliftWriteStep(
                title: "建目录 \(name)",
                rc: -1,
                ok: false,
                detail: "本地临时目录创建失败：\(error.localizedDescription)"
            ))
            return false
        }
        defer { try? FileManager.default.removeItem(at: stage) }

        let created = await injectFolder(
            pairingPath: pairingPath,
            source: stage.path,
            parent: parent,
            name: name
        )
        report.steps.append(AirliftWriteStep(
            title: "建目录 \(name)",
            rc: created.rc,
            ok: created.rc == 0,
            detail: created.detail,
            ms: msSince(started)
        ))
        log("     建目录 \(name) rc=\(created.rc)（用时 \(String(format: "%.1f", Double(msSince(started)) / 1000)) 秒）")
        return created.rc == 0
    }

    // MARK: FFI 包装（全部阻塞，放后台线程）

    /// 毫秒差（给每一步计时用）。airlift 每搬一个目录就是一次完整的
    /// AFC 暂存 + atc 同步提交，几秒级，所以「慢」的账要算在这一头。
    private static func msSince(_ start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    private static func consume(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr = ptr else { return nil }
        defer { al_string_free(ptr) }
        return String(validatingUTF8: ptr)
    }

    /// 探针 ①：往 target 写 canary 并回读。
    /// ⚠️ fix44：**rc==0 不等于写进去了** —— 27.2 上 rc=0 但 JSON 里
    /// `ok:false / newFileWrite:not-confirmed`。判决看 `verdict.confirmed`。
    static func canaryRun(pairing: String, target: String) async -> AirliftCanaryVerdict {
        let pairingPath = pairing
        let targetPath = target
        return await withCheckedContinuation { (cont: CheckedContinuation<AirliftCanaryVerdict, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var outJson: UnsafeMutablePointer<CChar>?
                var outError: UnsafeMutablePointer<CChar>?
                let rc = pairingPath.withCString { pc in
                    targetPath.withCString { tc in
                        al_exploit_run(pc, tc, nil, nil, &outJson, &outError)
                    }
                }
                let json = Self.consume(outJson)
                let err = Self.consume(outError)
                let detail = [json, err]
                    .compactMap { $0 }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                cont.resume(returning: Self.parseCanary(rc: Int(rc), detail: detail))
            }
        }
    }

    /// 从 canary 的 JSON 里挑出真正的判据。
    /// `detail` 可能是「JSON + 错误串」拼起来的，所以只截第一对花括号。
    static func parseCanary(rc: Int, detail: String) -> AirliftCanaryVerdict {
        guard let l = detail.firstIndex(of: "{"),
              let r = detail.lastIndex(of: "}"),
              l < r,
              let data = String(detail[l...r]).data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            // 拿不到 JSON ⇒ 退回老行为（只看 rc）。
            return AirliftCanaryVerdict(
                rc: rc, ok: rc == 0,
                newFileWrite: "unknown", exportRead: "unknown",
                exact: false, detail: detail
            )
        }
        return AirliftCanaryVerdict(
            rc: rc,
            ok: (obj["ok"] as? Bool) ?? (rc == 0),
            newFileWrite: (obj["newFileWrite"] as? String) ?? "unknown",
            exportRead: (obj["exportRead"] as? String) ?? "unknown",
            exact: (obj["exactBytesRecovered"] as? Bool) ?? false,
            detail: detail
        )
    }

    /// 探针 ②：把本地目录注入成 parent/name。
    static func injectFolder(
        pairingPath: String,
        source: String,
        parent: String,
        name: String
    ) async -> (rc: Int, detail: String) {
        let pairing = pairingPath
        let src = source
        let dest = parent
        let destName = name
        return await withCheckedContinuation { (cont: CheckedContinuation<(rc: Int, detail: String), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var outError: UnsafeMutablePointer<CChar>?
                let rc = pairing.withCString { pc in
                    src.withCString { sc in
                        dest.withCString { dc in
                            destName.withCString { nc in
                                al_exploit_inject_folder(pc, sc, dc, nc, nil, nil, &outError)
                            }
                        }
                    }
                }
                let err = Self.consume(outError)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                cont.resume(returning: (Int(rc), err))
            }
        }
    }

    /// 探针 ③：把本地目录里的文件覆盖到设备目录。
    static func writeDir(
        pairingPath: String,
        source: String,
        target: String
    ) async -> (rc: Int, detail: String) {
        let pairing = pairingPath
        let src = source
        let dst = target
        return await withCheckedContinuation { (cont: CheckedContinuation<(rc: Int, detail: String), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var outError: UnsafeMutablePointer<CChar>?
                let rc = pairing.withCString { pc in
                    src.withCString { sc in
                        dst.withCString { dc in
                            al_exploit_write_dir(pc, sc, dc, nil, nil, &outError)
                        }
                    }
                }
                let err = Self.consume(outError)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                cont.resume(returning: (Int(rc), err))
            }
        }
    }

    // MARK: 重启桌面

    /// fix42：通过配对隧道的 Diagnostics Relay 请求重启桌面（respring）。
    ///
    /// **这一步是「文件写进去了、合集页却没有卡片」之间缺的那一环。**
    /// PosterBoard 的画廊索引（`PRPosterRoleLockScreen-gallery-index.json`）
    /// 是它**渲染完**新条目之后才写的，索引里每一条都指向
    /// `…/descriptors/<UUID>/versions/N/scratch/SnapshotCache.cachedb/…/Snapshot.pks/`。
    /// 也就是说：光把文件塞进壁纸库不会有人去认领它 ——
    /// 必须让 PosterBoard 重新扫一遍库、把新条目渲染出来，索引才会多一条。
    /// 以前这一步只走 NeoSpring（WebKit 花招），27.2 上那条路可能已经不灵；
    /// 现在隧道这条路和它一起走，哪条通算哪条。
    static func requestRespring(pairingPath: String) async -> (rc: Int, detail: String) {
        let pairing = pairingPath
        return await withCheckedContinuation { (cont: CheckedContinuation<(rc: Int, detail: String), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var outError: UnsafeMutablePointer<CChar>?
                let rc = pairing.withCString { pc in
                    al_device_respring(pc, nil, nil, &outError)
                }
                let err = Self.consume(outError)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                cont.resume(returning: (Int(rc), err))
            }
        }
    }

    // MARK: 报告落盘

    /// 把回执写进 Documents（测试者可以直接取走回传）。
    @discardableResult
    static func saveReport(_ report: AirliftWriteReport, tag: String = "import") -> URL? {
        guard let data = report.jsonData() else { return nil }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let name = "vellum-\(tag)-\(Int(Date().timeIntervalSince1970)).json"
        let url = docs.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            DiagLog.append("airlift: 报告落盘失败 \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - airlift 自己的日志（fix45）

/// 把 Airlift Rust 核的 tracing 输出接下来。
///
/// 库里有大量直接指向病因的日志：
/// `airlift: ReadyForSync observed for '…'` / `AirTraffic: ReadyForSync not observed for '…'` /
/// `airlift: SyncAllowed observed (session=…)` / `airlift: atc sync notice (non-fatal): …` /
/// `airlift: readback bytes match canary? …`
///
/// 2026-10-31 在 27.2 上只看到「rc=0 但没落盘」，就是因为**这段日志从来没被接进来过**，
/// 只能看着 JSON 里的 ok=false 猜。接上之后它自己会说卡在哪一步。
final class AirliftLog {
    static let shared = AirliftLog()

    private let lock = NSLock()
    private var lines: [String] = []
    private var installed = false
    /// 只留最后这些行，避免把整个导入过程的网络日志都堆在回执里。
    private let capacity = 600

    /// 启动时装一次（库内部是全局 subscriber，重复调用返回 1，无副作用）。
    func install() {
        lock.lock()
        if installed { lock.unlock(); return }
        installed = true
        lock.unlock()
        _ = al_log_init({ _, msg in
            guard let msg = msg else { return }
            AirliftLog.shared.append(String(cString: msg))
        }, nil)
    }

    func append(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        lines.append(trimmed)
        if lines.count > capacity { lines.removeFirst(lines.count - capacity) }
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func reset() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }

    /// 只挑和同步/写入有关的行（reqwest 那些网络噪声不要）。
    func relevant() -> [String] {
        let keys = ["airlift:", "AirTraffic:", "atc", "Books", "canary", "sync",
                    "ReadyForSync", "SyncAllowed", "write", "inject", "manifest"]
        return snapshot().filter { line in
            keys.contains { line.localizedCaseInsensitiveContains($0) }
        }
    }

    /// 落到 Documents，电脑侧可以直接拉。
    @discardableResult
    func dumpToDocuments(tag: String = "airlift") -> URL? {
        let body = relevant().joined(separator: "\n")
        guard !body.isEmpty else { return nil }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("vellum-\(tag)-\(Int(Date().timeIntervalSince1970)).log")
        do {
            try Data(body.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}

// MARK: - 系统日志取证（fix42）

/// 抓设备 syslog 里与壁纸/海报有关的行。
///
/// AirTraffic 没有读原语，容器在 27.x 上也读不到，
/// 于是「PosterBoard 到底认不认这条壁纸」只有一个说得清的来源：
/// **它自己的日志**。重启桌面之后 PosterBoard 会重新扫库并渲染，
/// 它对这条新描述符的反应（收录 / 拒绝 / 报重复 / 报缺版本）都会落在日志里。
final class AirliftSyslogCollector {
    static let shared = AirliftSyslogCollector()

    /// 只留这些关键词的行，别把整台设备的日志搬回来。
    static let keywords = [
        "posterboard", "posterkit", "collectionsposter", "mercuryposter",
        "prposter", "poster", "snapshot", "gallery", "wallpaper"
    ]

    private let lock = NSLock()
    private var lines: [String] = []
    /// fix42：增量落盘的文件句柄。重启桌面会把本 App 一起关掉，
    /// 内存里的行会跟着消失 —— 写进文件的行能活下来，
    /// 这就是「重启之后 PosterBoard 自己说了什么」的唯一证据。
    private var fileURL: URL?
    private var fileHandle: FileHandle?

    /// 开一个落盘文件，之后每一行都实时写进去（重启把 App 杀掉也不丢）。
    @discardableResult
    func beginFile() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("vellum-syslog-\(Int(Date().timeIntervalSince1970)).log")
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        fileURL = url
        fileHandle = try? FileHandle(forWritingTo: url)
        return url
    }

    /// 关掉句柄，让内容刷到盘上（进程被杀时系统也会关，这里只是提前收尾）。
    func closeFile() {
        lock.lock()
        defer { lock.unlock() }
        if let handle = fileHandle {
            try? handle.close()
        }
        fileHandle = nil
    }

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        if lines.count >= 400 { return }
        lines.append(line)
        guard let handle = fileHandle else { return }
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        lines.removeAll()
    }
}

/// 起/停 syslog 流。流本身阻塞在后台线程上，靠 `al_syslog_stream_stop()` 收尾。
///
/// ⚠️ 别和写入链路同时开：两者共用同一条 RSD 隧道，并发会互相拖。
/// 现在的顺序是「写完 → 重启 → 抓日志」，天然不冲突。
enum AirliftSyslog {
    @discardableResult
    static func start(pairingPath: String) -> Thread {
        let thread = Thread {
            var outError: UnsafeMutablePointer<CChar>? = nil
            pairingPath.withCString { pairC in
                al_syslog_stream_start(
                    pairC,
                    { _, line in
                        guard let line = line else { return }
                        let text = String(cString: line)
                        let lower = text.lowercased()
                        for key in AirliftSyslogCollector.keywords where lower.contains(key) {
                            AirliftSyslogCollector.shared.append(text)
                            break
                        }
                    },
                    nil,
                    &outError
                )
            }
            if let p = outError { al_string_free(p) }
        }
        thread.name = "Vellum.SyslogCapture"
        thread.stackSize = 4 * 1024 * 1024
        thread.qualityOfService = .utility
        thread.start()
        return thread
    }

    static func stop() {
        al_syslog_stream_stop()
    }
}
