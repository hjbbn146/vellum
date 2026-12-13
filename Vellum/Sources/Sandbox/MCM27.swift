//
//  MCM27.swift
//  Vellum
//
//  iOS 27.2 MCM 逃逸通道的 Swift 封装（实现在 Sources/Bridge/MCM27Escape.m）。
//
//  与 BadQuery 的关系是**补位，不是替换**：
//    BadQuery.grantAccess 先试老的 class-13 partDomain 穿越；27.2 上它被封堵后
//    才调用这里。两条都失败时，调用方按原有逻辑回退到配对隧道 / AirTraffic /
//    备份回刷，旧链一行业务逻辑都不用改。
//
//  拿到的 handle 与 BadQuery 同契约：进程生命周期内一直保留，不主动 release，
//  这样后续 TendiesEngine.flashTendies 写 descriptor 时扩展仍然有效。
//

import Foundation
import Darwin
import MachO

enum MCM27 {
    struct Result {
        let ok: Bool
        let code: Int64
        let strategy: String
        let message: String
        /// ⭐ fix56：拿到权限后**应该用哪条路径**访问目标。
        /// containermanagerd 签的扩展只覆盖 `<app group>/Library/Caches`，
        /// 不覆盖 symlink 解析后的真实路径 —— 用原路径访问一定失败。
        /// 空串表示「直接用原路径」（极少数策略如此）。
        let link: String
    }

    /// 沙盒扩展只要 consume 过就一直有效，这里留着引用便于诊断与将来回收。
    private static var retainedHandles: [Int64] = []
    private static let lock = NSLock()

    // MARK: - 诊断 / 设置

    /// 给日志与界面看的通道名：没启用新通道时明确写「旧通道」。
    static var channelLabel: String {
        let s = cstring(MCM27LastStrategy())
        if s.isEmpty || s == "none" { return "旧通道（class 13 traversal）" }
        return s + "（iOS 27.2 新通道）"
    }

    /// 27.2 主路径要系统真的分配了 app group 容器；没有就走 class-2 回退或旧链。
    static var hasAppGroup: Bool { MCM27HasAppGroup() }
    static var groupID: String { cstring(MCM27GroupID()) }
    static var lastCode: Int64 { MCM27LastCode() }
    /// fix54：失败时的人话原因（比错误码有用）。
    static var lastDetail: String { cstring(MCM27LastDetail()) }

    /// class-2 回退（临时移动自身 Library）。
    /// fix54 起 iOS 27+ 默认开启 —— 27.2 上 app group 那条路经常拿不到容器，
    /// 不试这条就等于这台机器根本没有本机直写通道。
    static var class2OptIn: Bool {
        get { MCM27Class2OptIn() }
        set { MCM27SetClass2OptIn(newValue) }
    }

    /// 按系统版本算的默认值（iOS 27 及以上为 true）。
    static var class2AutoDefault: Bool { MCM27Class2AutoDefault() }
    /// 连续两次中断后自动禁用。
    static var class2Disabled: Bool { MCM27Class2Disabled() }
    /// 清掉禁用标记与中断计数，让用户能再试一次。
    static func resetClass2() { MCM27ResetClass2() }

    /// App 启动时调一次：还原上次崩溃/被杀留下的 symlink 与备份目录。
    static func recoverIfNeeded() { MCM27RecoverStale() }

    /// 给界面用的一行状态。
    static var statusSummary: String {
        var parts: [String] = []
        parts.append(hasAppGroup ? "有 app group（\(groupID)）" : "没有 app group")
        if class2Disabled {
            parts.append("class-2 回退已自动禁用")
        } else {
            parts.append(class2OptIn ? "class-2 回退已开" : "class-2 回退已关")
        }
        if lastCode < 0 {
            let detail = lastDetail
            parts.append("上次失败 \(lastCode)" + (detail.isEmpty ? "" : "：\(detail)"))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 权限

    static func grantAccess(atPath path: String) -> Result {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Result(ok: false, code: -255, strategy: "none",
                          message: "路径无效。", link: "")
        }

        let handle = trimmed.withCString { MCM27Escape($0) }
        let strategy = cstring(MCM27LastStrategy())
        let link = cstring(MCM27LastLink())
        guard handle >= 0 else {
            return Result(ok: false, code: handle, strategy: strategy,
                          message: describe(handle), link: link)
        }

        lock.lock()
        retainedHandles.append(handle)
        lock.unlock()

        // 与 BadQuery 同款 probe，但**必须走 link 路径**：
        // 沙盒扩展是按 path 前缀匹配的，只有 `<group>/Library/Caches/...` 这一支
        // 才在扩展范围内；拿真实 target 去问永远是 false（fix55 之前的病根）。
        let probePath = link.isEmpty ? trimmed : link
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: probePath), fm.isWritableFile(atPath: probePath) else {
            // fix57：handle 签出来了但 probe 不过，必须自己还掉租约。
            // 以前这里直接返回失败，symlink 和 handle 全留在那儿，下一次
            // 任何功能再取权都是 -2，class-2 熔断随后被打满、全变 -7。
            // 真机日志里 code=22 之后紧跟着的一串 -2/-7 就是这么来的。
            lock.lock()
            retainedHandles.removeAll { $0 == handle }
            lock.unlock()
            endLease(handle)
            DiagLog.append("mcm27: probe 失败已自动还原租约 \(probePath)")
            return Result(
                ok: false,
                code: handle,
                strategy: strategy,
                message: "沙盒扩展已获取，但目标仍不可读写（probe=\(probePath)）。",
                link: link
            )
        }
        return Result(ok: true, code: handle, strategy: strategy,
                      message: "已获取读写权限。", link: link)
    }

    /// 结束租约：释放扩展并把 app group 的 `Library/Caches` 还原成真目录。
    static func endLease(_ handle: Int64) {
        MCM27EndEscape(handle)
    }

    /// inode 暴力枚举目录的直接子项（沙盒不让 readdir 别人的容器）。
    static func listChildren(of dir: String, maxInode: UInt64 = 400_000) -> [String] {
        var out: UnsafeMutablePointer<CChar>?
        let rc = dir.withCString { MCM27ListChildren($0, maxInode, &out) }
        guard rc == 0, let buffer = out else { return [] }
        defer { free(buffer) }
        let text = String(cString: buffer)
        guard !text.isEmpty else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    // MARK: - fix84 · 权限无关的容器内部扫描

    /// 一次全卷 fsgetpath 扫描，找出所有以 `suffix` 结尾的**任意深度**路径。
    /// 不需要目标目录的任何读权限 —— 这是 iOS 27 上能列出别人容器里
    /// `.cpbitmap` 的唯一稳定手段（FileManager.enumerator 会直接 EPERM）。
    /// - rootPrefix: 传 nil 扫整卷（一次拿到所有容器，按 UUID 分组）；
    ///               传容器根则只返回该容器内的路径。
    static func scanPaths(rootPrefix: String? = nil,
                          suffix: String? = ".cpbitmap",
                          maxInode: UInt64 = 400_000,
                          maxResults: UInt32 = 2048)
        -> (paths: [String], rc: Int32, errnoCode: Int32,
            scanned: UInt64, hits: UInt64) {
        var out: UnsafeMutablePointer<CChar>?
        var err: Int32 = 0
        var scanned: UInt64 = 0
        var hits: UInt64 = 0
        // C 侧约定：空串 = 整卷 / 不过滤（避免纯 C 头用 _Nullable）
        let prefixText = rootPrefix ?? ""
        let suffixText = suffix ?? ""
        let rc: Int32 = prefixText.withCString { p in
            suffixText.withCString { s in
                MCM27ScanPathsByInode(p, s, maxInode, maxResults,
                                      &out, &err, &scanned, &hits)
            }
        }
        guard rc == 0, let buffer = out else {
            return ([], rc, err, scanned, hits)
        }
        defer { free(buffer) }
        let text = String(cString: buffer)
        guard !text.isEmpty else { return ([], rc, err, scanned, hits) }
        return (text.split(separator: "\n", omittingEmptySubsequences: true)
                    .map(String.init), rc, err, scanned, hits)
    }

    /// 逐级 O_NOFOLLOW 列单层目录，返回 (名字, 类型字符) 与真实 errno。
    /// 用于诊断：区分「沙盒拒绝 EPERM」「不存在 ENOENT」「IO 错误」。
    static func listDirNoLinks(_ dir: String,
                               maxEntries: UInt32 = 512)
        -> (entries: [(String, Character)], rc: Int32, errnoCode: Int32) {
        var out: UnsafeMutablePointer<CChar>?
        var err: Int32 = 0
        let rc = dir.withCString { MCM27ListDirNoLinks($0, maxEntries, &out, &err) }
        guard rc == 0, let buffer = out else { return ([], rc, err) }
        defer { free(buffer) }
        let text = String(cString: buffer)
        var result: [(String, Character)] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 2, let t = parts[1].first {
                result.append((String(parts[0]), t))
            }
        }
        return (result, rc, err)
    }

    // MARK: - 内部

    private static func cstring(_ p: UnsafePointer<CChar>?) -> String {
        guard let p = p else { return "" }
        return String(cString: p)
    }

    private static func describe(_ code: Int64) -> String {
        switch code {
        case -255: return "路径无效。"
        case -1: return "无法解析 containermanager 符号。"
        case -2: return "无法创建查询，或准备 app group / Library 失败。"
        case -3: return "容器查询被拒绝。"
        case -4: return "内核拒绝签发沙盒扩展，或建符号链接失败。"
        case -5: return "沙盒扩展 consume 失败。"
        case -6: return "没有可用的 app group（27.2 主路径需要 app group entitlement）。"
        case -7: return "class-2 回退没开启，或这个进程已经试过并熔断了。"
        case -8: return "扩展/查询失败，而且自身 Library 没换回去（重启 App 会自动恢复）。"
        default: return "未知错误（\(code)）。"
        }
    }
}

// MARK: - fix68 · 严格对齐 Erosion-CN 的 WorseQuery 契约
//
// 为什么不复用上面的 MCM27.grantAccess：
//   MCM27.grantAccess 是「租约式」——成功后**保留** symlink，要求调用方走
//   `<group>/Library/Caches` 前缀，壁纸链路（DirectWallpaperStore）依赖这个契约。
//   但真实 worse_query 的语义**相反**：签完立即删 symlink 重建 Caches，
//   扩展绑定 target 的 vnode，调用方用 canonical 原路径读写。
//   系统调整与容器清理必须按真实语义走，否则就是真机上的
//   「写入失败 / 目录取权失败 / 清理无权限」。
//
// 逐条对齐 cn/Erosion/Exploits/WorseQuerySwift.swift：
//   · getAppGroup(): SecTask → Mach-O entitlements 回退 → 候选优先级 → containerURL 验证
//   · grantAccess(path:): canonical 复用 → worse_query(canonical, group, alt, false)
//     → 错误码映射 → **canonical 原路径**可读写校验 → 记 handle
//   · hasActiveAccess / releaseAccess: 按 canonical 精确复用与归还
enum WorseQuery {
    private static let lock = NSLock()
    private static var activeHandles: [String: Int64] = [:]
    private static var cachedGroup: String?
    private static let fallbackGroup = "group.com.vellum.studio.mcm27"

    struct Result {
        let ok: Bool
        let code: Int64
        let message: String
    }

    // MARK: - App Group（照抄真实 getAppGroup 的优先级）

    static func getAppGroup() -> String {
        lock.lock()
        if let cached = cachedGroup { lock.unlock(); return cached }
        lock.unlock()

        var signedGroups: [String] = []
        if let task = SecTaskCreateFromSelf(nil),
           let value = SecTaskCopyValueForEntitlement(
               task, "com.apple.security.application-groups" as CFString, nil),
           let groups = value as? [String], !groups.isEmpty {
            signedGroups = groups
            DiagLog.append("wq: SecTask 读到 \(groups.count) 个 App Group")
        } else if let fallback = readMachOAppGroups(), !fallback.isEmpty {
            signedGroups = fallback
            DiagLog.append("wq: Mach-O 签名段解析到 \(fallback.count) 个 App Group")
        }

        var candidates: [String] = []
        let bundleGroup = "group." + (Bundle.main.bundleIdentifier ?? "")
        for preferred in [bundleGroup, fallbackGroup]
        where signedGroups.contains(preferred) && !candidates.contains(preferred) {
            candidates.append(preferred)
        }
        for item in signedGroups
        where item.hasPrefix("group.") && !candidates.contains(item) {
            candidates.append(item)
        }

        let fm = FileManager.default
        for candidate in candidates
        where fm.containerURL(forSecurityApplicationGroupIdentifier: candidate) != nil {
            lock.lock(); cachedGroup = candidate; lock.unlock()
            return candidate
        }
        if let first = candidates.first {
            lock.lock(); cachedGroup = first; lock.unlock()
            return first
        }

        // C 层多来源（Info.plist / embedded.mobileprovision）兜底
        let extra = String(cString: MCM27WorseResolveGroup())
        let resolved = extra.isEmpty ? fallbackGroup : extra
        lock.lock(); cachedGroup = resolved; lock.unlock()
        DiagLog.append("wq: 候选全空，回退 \(resolved)")
        return resolved
    }

    static var groupID: String { getAppGroup() }

    // MARK: - 取权（照抄真实 grantAccess 的判定顺序）

    static func grantAccess(path: String) -> Result {
        if path.isEmpty {
            return Result(ok: false, code: 0, message: "目标路径为空")
        }
        let canonical = (path as NSString).standardizingPath
        let fm = FileManager.default

        lock.lock()
        if let existing = activeHandles[canonical],
           fm.isReadableFile(atPath: canonical),
           fm.isWritableFile(atPath: canonical) {
            lock.unlock()
            return Result(ok: true, code: existing, message: "复用已有扩展")
        }
        lock.unlock()

        let group = getAppGroup()
        // 真实实现：只有 iOS 26 的 AppGroup 路径换 alt flags。
        let primaryAlt = canonical.contains("/var/mobile/Containers/Shared/AppGroup")
            && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26

        // fix70：flags 不再按版本号猜死，两组都实测。
        // C 层 MCM27WorseQuery 的 altFlags 直接决定 0x0800000000 / 0x8000000000；
        // 原实现只在「iOS 26 + AppGroup 路径」用 alt，iOS 27 上永远只试
        // 0x8000000000 一种。侧载 / 27.x 上一旦这组 flags 不被接受，
        // 整条清理链就全军覆没成「没有权限」。先按参考值试，失败反着再试一次。
        let alts: [Bool] = primaryAlt ? [true, false] : [false, true]
        var successHandle: Int64?
        var successAlt = primaryAlt
        var lastHandle: Int64 = -1
        var lastError: String?

        for alt in alts {
            let h = canonical.withCString { cPath in
                group.withCString { cGroup in
                    MCM27WorseQuery(cPath, cGroup, alt, false)
                }
            }
            var err: String?
            switch h {
            case -1: err = "无法访问 App Group（\(group)）"
            case -2: err = "解析系统函数失败"
            case -3: err = "创建查询句柄失败"
            case -4: err = "创建符号链接失败"
            case -5: err = "沙盒查询被拒绝"
            case -6: err = "内核拒绝下发沙盒扩展令牌（目标不在可授权容器路径内）"
            case -255: err = "目标路径不存在"
            default: err = nil
            }

            let readable = fm.isReadableFile(atPath: canonical)
            let writable = fm.isWritableFile(atPath: canonical)
            if err == nil && (!writable || !readable) {
                err = "该路径仍无法被当前应用沙盒正常读写"
            }

            if err == nil {
                successHandle = h
                successAlt = alt
                break
            }
            // 拿到 handle 但 probe 不过：先还掉再试下一组 flags，
            // 不能把无效 handle 留在内核侧（fix57 的租约泄漏教训）。
            if h >= 0 { MCM27WorseRelease(h) }
            lastHandle = h
            lastError = err
            let flagName = alt ? "0x0800000000" : "0x8000000000"
            DiagLog.append("wq: flags=\(flagName) DENIED \(canonical) "
                           + "code=\(h) \(err ?? "未知")")
        }

        guard let handle = successHandle else {
            DiagLog.append("wq: DENIED \(canonical) code=\(lastHandle) \(lastError ?? "")")
            return Result(ok: false, code: lastHandle,
                          message: lastError ?? "取权失败")
        }

        let usedFlag = successAlt ? "0x0800000000" : "0x8000000000"
        DiagLog.append("wq: OK \(canonical) flags=\(usedFlag) handle=\(handle)")
        lock.lock()
        if let old = activeHandles[canonical], old >= 0, old != handle {
            MCM27WorseRelease(old)
        }
        activeHandles[canonical] = handle
        lock.unlock()
        return Result(ok: true, code: handle, message: "已获取读写权限")
    }

    static func hasActiveAccess(path: String) -> Bool {
        let canonical = (path as NSString).standardizingPath
        lock.lock(); defer { lock.unlock() }
        return activeHandles[canonical] != nil
    }

    static func releaseAccess(path: String) {
        let canonical = (path as NSString).standardizingPath
        lock.lock()
        let handle = activeHandles.removeValue(forKey: canonical)
        lock.unlock()
        if let handle, handle >= 0 { MCM27WorseRelease(handle) }
    }

    static func releaseAll() {
        lock.lock()
        let handles = activeHandles.values
        activeHandles.removeAll()
        lock.unlock()
        for handle in handles where handle >= 0 { MCM27WorseRelease(handle) }
    }

    // MARK: - Mach-O embedded entitlements 回退（第三方重签时 SecTask 会读空）

    private static func readMachOAppGroups() -> [String]? {
        let execPath: String?
        if let cPath = _dyld_get_image_name(0) {
            execPath = String(cString: cPath)
        } else {
            execPath = Bundle.main.executablePath
        }
        guard let path = execPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path),
                                   options: .mappedIfSafe),
              let entitlements = parseEntitlements(in: data) else {
            return nil
        }
        return entitlements["com.apple.security.application-groups"] as? [String]
    }

    private static func inRange(_ offset: Int, _ length: Int, _ total: Int) -> Bool {
        offset >= 0 && length >= 0 && offset <= total && length <= total - offset
    }

    private static func readU32(_ buf: UnsafeRawBufferPointer, _ offset: Int) -> UInt32? {
        guard inRange(offset, 4, buf.count), let base = buf.baseAddress else { return nil }
        var value: UInt32 = 0
        memcpy(&value, base.advanced(by: offset), 4)
        return value
    }

    private static func readU64(_ buf: UnsafeRawBufferPointer, _ offset: Int) -> UInt64? {
        guard inRange(offset, 8, buf.count), let base = buf.baseAddress else { return nil }
        var value: UInt64 = 0
        memcpy(&value, base.advanced(by: offset), 8)
        return value
    }

    private static func parseCSBlob(_ buf: UnsafeRawBufferPointer) -> [String: Any]? {
        guard let magicBE = readU32(buf, 0),
              UInt32(bigEndian: magicBE) == 0xfade0cc0,
              let totalBE = readU32(buf, 4),
              let countBE = readU32(buf, 8) else { return nil }
        let total = Int(UInt32(bigEndian: totalBE))
        let count = Int(UInt32(bigEndian: countBE))
        guard total >= 12, total <= buf.count,
              count >= 0, count <= (total - 12) / 8,
              let base = buf.baseAddress else { return nil }

        for i in 0..<count {
            guard let offBE = readU32(buf, 12 + i * 8 + 4) else { continue }
            let blobOffset = Int(UInt32(bigEndian: offBE))
            guard inRange(blobOffset, 8, total),
                  let blobMagicBE = readU32(buf, blobOffset),
                  let blobLenBE = readU32(buf, blobOffset + 4) else { continue }
            let blobMagic = UInt32(bigEndian: blobMagicBE)
            let blobLen = Int(UInt32(bigEndian: blobLenBE))
            guard blobMagic == 0xfade7171, blobLen > 8,
                  inRange(blobOffset, blobLen, total) else { continue }
            let plistData = Data(bytes: base.advanced(by: blobOffset + 8),
                                 count: blobLen - 8)
            if let dict = (try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil)) as? [String: Any] {
                return dict
            }
        }
        return nil
    }

    private static func parseThinMachO(_ buf: UnsafeRawBufferPointer) -> [String: Any]? {
        guard let magic = readU32(buf, 0) else { return nil }
        let is64 = (magic == MH_MAGIC_64)
        guard is64 || magic == MH_MAGIC else { return nil }
        let headerSize = is64 ? MemoryLayout<mach_header_64>.size
                              : MemoryLayout<mach_header>.size
        guard buf.count >= headerSize,
              let ncmds = readU32(buf, 16),
              let sizeofcmds = readU32(buf, 20) else { return nil }
        let cmdBytes = Int(sizeofcmds)
        let cmdCount = Int(ncmds)
        guard inRange(headerSize, cmdBytes, buf.count),
              cmdCount <= cmdBytes / MemoryLayout<load_command>.size,
              let base = buf.baseAddress else { return nil }

        var cursor = headerSize
        let end = headerSize + cmdBytes
        for _ in 0..<cmdCount {
            guard inRange(cursor, MemoryLayout<load_command>.size, end),
                  let cmd = readU32(buf, cursor),
                  let cmdsize = readU32(buf, cursor + 4) else { return nil }
            let step = Int(cmdsize)
            guard step >= MemoryLayout<load_command>.size,
                  inRange(cursor, step, end) else { return nil }
            if cmd == UInt32(LC_CODE_SIGNATURE) {
                guard step >= MemoryLayout<linkedit_data_command>.size,
                      let dataoff = readU32(buf, cursor + 8),
                      let datasize = readU32(buf, cursor + 12) else { return nil }
                let sigOff = Int(dataoff)
                let sigSize = Int(datasize)
                guard inRange(sigOff, sigSize, buf.count) else { return nil }
                let slice = UnsafeRawBufferPointer(start: base.advanced(by: sigOff),
                                                   count: sigSize)
                return parseCSBlob(slice)
            }
            cursor += step
        }
        return nil
    }

    private static func parseEntitlements(in data: Data) -> [String: Any]? {
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> [String: Any]? in
            if let thin = parseThinMachO(buf) { return thin }
            guard buf.count >= MemoryLayout<fat_header>.size,
                  let magicBE = readU32(buf, 0),
                  let nfatBE = readU32(buf, 4),
                  let base = buf.baseAddress else { return nil }
            let magic = UInt32(bigEndian: magicBE)
            let isFat64 = (magic == FAT_MAGIC_64)
            guard isFat64 || magic == FAT_MAGIC else { return nil }
            let archCount = Int(UInt32(bigEndian: nfatBE))
            let stride = isFat64 ? MemoryLayout<fat_arch_64>.size
                                 : MemoryLayout<fat_arch>.size
            guard archCount >= 0,
                  archCount <= (buf.count - MemoryLayout<fat_header>.size) / stride else {
                return nil
            }

            let loadedHeader = _dyld_get_image_header(0)
            for i in 0..<archCount {
                let item = MemoryLayout<fat_header>.size + i * stride
                guard let cpuBE = readU32(buf, item),
                      let subBE = readU32(buf, item + 4) else { continue }
                let cpu = cpu_type_t(Int32(bitPattern: UInt32(bigEndian: cpuBE)))
                let sub = cpu_subtype_t(Int32(bitPattern: UInt32(bigEndian: subBE)))
                if let loaded = loadedHeader {
                    let subMasked = UInt32(bitPattern: sub) & ~CPU_SUBTYPE_MASK
                    let loadedSubMasked = UInt32(bitPattern: loaded.pointee.cpusubtype)
                        & ~CPU_SUBTYPE_MASK
                    if cpu != loaded.pointee.cputype || subMasked != loadedSubMasked {
                        continue
                    }
                }
                let sliceOff: Int
                let sliceLen: Int
                if isFat64 {
                    guard let offBE = readU64(buf, item + 8),
                          let lenBE = readU64(buf, item + 16),
                          let o = Int(exactly: UInt64(bigEndian: offBE)),
                          let l = Int(exactly: UInt64(bigEndian: lenBE)) else { continue }
                    sliceOff = o
                    sliceLen = l
                } else {
                    guard let offBE = readU32(buf, item + 8),
                          let lenBE = readU32(buf, item + 12) else { continue }
                    sliceOff = Int(UInt32(bigEndian: offBE))
                    sliceLen = Int(UInt32(bigEndian: lenBE))
                }
                guard inRange(sliceOff, sliceLen, buf.count) else { continue }
                let slice = UnsafeRawBufferPointer(start: base.advanced(by: sliceOff),
                                                   count: sliceLen)
                if let parsed = parseThinMachO(slice) { return parsed }
            }
            return nil
        }
    }
}
