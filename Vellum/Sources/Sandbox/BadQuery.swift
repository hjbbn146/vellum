//
//  BadQuery.swift
//  Swift wrapper around the containermanager query primitive.
//
//  The primitive asks containermanagerd for a sandbox extension covering a
//  system-group path. It is the same technique used by Erosion and 3105 to
//  reach MobileGestalt; the C implementation is taken from 3105 (GPL-3.0).
//

import Darwin
import Foundation

enum BadQuery {
    /// Sandbox extensions stay valid for the lifetime of the process, so the
    /// returned handles are kept alive for as long as the app is running.
    private static var retainedHandles: [Int64] = []
    private static let lock = NSLock()

    struct Result {
        let ok: Bool
        let code: Int64
        let message: String
        /// ⭐ fix56：拿到权限后应该用哪条路径访问。空串 = 直接用原路径。
        /// MCM27（class 7 symlink）必须用这条，否则沙盒照样拒。
        var link: String = ""
    }

    static func grantAccess(
        atPath path: String,
        probeFile: String? = nil
    ) -> Result {
        // fix62：这条 overload 给系统调整 / 卡面 / 键盘 / 容器诊断等其他链路用。
        // ⚠️ 永远传 nil —— 它们绝不能被壁纸调度器临时切走取权原语。
        // 只有 DirectWallpaperStore.grantAccess(to:) 会显式传当前通道。
        return grantAccess(atPath: path, probeFile: probeFile, channel: nil)
    }

    /// fix62：指定通道的取权入口。channel == nil 时与原实现逐字等价。
    static func grantAccess(
        atPath path: String,
        probeFile: String? = nil,
        channel: WallpaperChannel?
    ) -> Result {
        if let channel = channel {
            return grantViaChannel(channel, path: path, probeFile: probeFile)
        }
        var cPath = path.utf8CString

        // ⚠️ `create=false` 会让原生函数先做一次 `lstat(path)`。SystemGroup
        // 容器（PosterBoard / MobileGestalt）在沙盒里对这个进程是隐藏的，
        // lstat 必然失败并直接返回 -254，后面的容器查询根本没机会执行 ——
        // 这就是「每次都写不进去」的真正原因。失败时用 `create=true`
        // 跳过 lstat 重试一次。
        var codes: [Int64] = []
        let code: Int64 = cPath.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return -255 }
            let strict = bad_query(base, false, nil, false)
            codes.append(strict)
            guard strict == -254 else { return strict }
            let skippingStat = bad_query(base, true, nil, false)
            codes.append(skippingStat)
            return skippingStat
        }

        guard code >= 0 else {
            // ★ fix50：iOS 27.2 补上了 partDomain 的 ".." 校验，老的 class-13
            //   穿越必然失败。这里让新 MCM27 通道补位（class 7 + part 目录
            //   symlink）；它也不行就返回原来的错误，调用方按老逻辑回退到
            //   配对隧道 / AirTraffic / 备份回刷 —— 旧链完全不动。
            let mcm = MCM27.grantAccess(atPath: path)
            if mcm.ok {
                DiagLog.append("mcm27 OK \(path) strategy=\(mcm.strategy) handle=\(mcm.code) link=\(mcm.link)")
                return Result(
                    ok: true,
                    code: mcm.code,
                    message: "已获取读写权限（MCM27 · \(mcm.strategy)）。",
                    link: mcm.link
                )
            }
            DiagLog.append("mcm27 DENIED \(path) code=\(mcm.code) strategy=\(mcm.strategy) msg=\(mcm.message)")

            // fix57：以前这里只报老通道的 -254（"目标路径不存在"），把 MCM27
            // 的真实诊断整个吞掉 —— 用户看到「路径不存在」，实际上是沙盒挡住了
            // lstat，或是 symlink 指向的目标目录没建出来。现在两路原因都说清楚。
            let previous = codes.dropLast().map { String($0) }.joined(separator: "，")
            var message = "取权失败：\(describe(code))"
            message += "；MCM27 \(mcm.strategy)：\(mcm.message)"
            let lastErrno = bad_query_last_errno()
            if lastErrno != 0 {
                message += "（errno \(lastErrno)：\(String(cString: strerror(lastErrno)))）"
            }
            if !previous.isEmpty {
                message += "（先试 \(previous)）"
            }
            return Result(ok: false, code: code, message: message)
        }

        lock.lock()
        retainedHandles.append(code)
        lock.unlock()

        let probePath: String
        if let probeFile, !probeFile.isEmpty {
            probePath = (path as NSString).appendingPathComponent(probeFile)
        } else {
            probePath = path
        }

        let fileManager = FileManager.default
        guard fileManager.isReadableFile(atPath: probePath),
              fileManager.isWritableFile(atPath: probePath) else {
            return Result(ok: false, code: code, message: "沙盒扩展已获取，但目标仍不可读写。")
        }

        if probeFile != nil {
            let fd = open(probePath, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
            if fd < 0 {
                return Result(
                    ok: false,
                    code: code,
                    message: "沙盒扩展已获取，但目标仍不可写（errno \(errno)）。"
                )
            }
            close(fd)
        }

        return Result(ok: true, code: code, message: "已获取读写权限。")
    }

    // MARK: - fix62 通道注册表接入

    /// 每条通道对应一种真实可跑的取权手段。
    /// ⚠️ 回环设备 / AirTraffic 不靠本机取权，这里明确返回「不走本机」，
    ///    由调度器去连隧道；不能静默假装成功（fix55 的教训）。
    private static func grantViaChannel(
        _ channel: WallpaperChannel,
        path: String,
        probeFile: String?
    ) -> Result {
        switch channel {
        case .hotd0g:
            // ★ build254：新版沙盒逃逸（siriactionsd XPC + Photos/LocalStorage 穿越）。
            // 和下面几条的本质区别：不需要 entitlement，Apple ID 自签就能用。
            // ★ build267：hotd0g 在真机上被 siriactionsd 的 allowConnection 拒死
            //  （签名缺 com.apple.developer.siri），现在由 MobileHouseArrest /
            //  ContainerManager 后端接手 —— 同一个入口，内部先走 MCM。
            let grant = Hotd0g.grant(path)
            let backendName = grant.stage == "mcm" ? "MobileHouseArrest" : "hotd0g"
            guard grant.ok else {
                return Result(ok: false, code: -920,
                              message: "\(backendName) 取权失败：\(grant.detail)")
            }
            // 上游已经验证过 urlMatches / afterOpenError；这里再用 POSIX 复核一次，
            // 「扩展拿到了但目标仍读不出」必须说清楚，不能当成功。
            let probePath: String
            if let probeFile, !probeFile.isEmpty {
                probePath = (path as NSString).appendingPathComponent(probeFile)
            } else {
                probePath = path
            }
            let fm = FileManager.default
            guard fm.isReadableFile(atPath: probePath) else {
                return Result(ok: false, code: -921,
                              message: "\(backendName)：扩展拿到了（\(grant.stage)），但目标仍不可读。")
            }
            return Result(ok: true, code: 1, message: "已获取读写权限（\(backendName) · \(grant.stage)）。")

        case .loopbackTunnel, .airTrafficDirect:
            return Result(
                ok: false,
                code: -900,
                message: "\(channel.title) 不走本机取权，由配对隧道 / AirTraffic 负责。"
            )

        case .kernelDirect:
            // 内核直刷：3106 内核链已脱沙盒，进程无沙盒限制，不走任何本机沙盒逃逸。
            // 正常情况下 DirectWallpaperStore.grantAccess 会在更上层短路，
            // 这里兜底返回失败，避免误把「没跑内核链」当成功。
            return Result(
                ok: false,
                code: -901,
                message: "内核直刷不走沙盒取权；请先由内核链脱沙盒。"
            )

        case .class13Free, .badQueryLegacy:
            // TerminalSBX 的 fallback primitive：class 13 + partDomain 相对穿越。
            // 不需要 app group 容器，所以普通 ID 签 / 免费证书也能拿到扩展。
            return class13Only(path: path, probeFile: probeFile,
                               label: channel.title)

        case .worseQueryFree, .paidMCM27, .containerEnumeration,
             .pathleakInode, .class2Fallback:
            // 新漏洞普通版主通道带启动竞态重试；其余只探一次，别把导入拖慢。
            _ = MCM27ResolveGroupWithRetry(channel == .worseQueryFree ? 15 : 1)
            let mcm = MCM27.grantAccess(atPath: path)
            if mcm.ok {
                return Result(
                    ok: true,
                    code: mcm.code,
                    message: "已获取读写权限（\(channel.title) · \(mcm.strategy)）。",
                    link: mcm.link
                )
            }
            return Result(ok: false, code: mcm.code,
                          message: "\(channel.title)：\(mcm.message)")
        }
    }

    // MARK: - fix70 · 给自动清理用的「免 App Group」取权入口
    //
    // 为什么需要：fix68 的 WorseQuery 强依赖
    //   containerURLForSecurityApplicationGroupIdentifier: 能打开 App Group 容器，
    //   拿不到就直接 -1。侧载重签（免费证书 / Sideloadly / TrollStore 重签）常把
    //   com.apple.security.application-groups 丢掉，整条清理取权链就死在第一步，
    //   界面表现成「没有权限」。
    //
    // class-13 partDomain 相对穿越（fix62 / SKILL.md 的「刚刚那个漏洞」）**不需要**
    // app group 容器、不需要回环设备、不需要配对，普通 ID 签也能拿到沙盒扩展。
    // 这里把它包装成 cleaner 可直接调用的入口，作为 WorseQuery 失败时的补位。
    //
    // ⚠️ 契约差异：class-13 签出的扩展按进程生命周期保留（retainedHandles），
    //    不能拿 WorseQuery.releaseAccess 去还。所以下面按 canonical 去重，
    //    避免扫描 / 清理两个阶段对每个容器反复签。
    private static var freeGrantedPaths: Set<String> = []

    static func hasFreeAccess(atPath path: String) -> Bool {
        let key = (path as NSString).standardizingPath
        lock.lock()
        defer { lock.unlock() }
        return freeGrantedPaths.contains(key)
    }

    static func grantFreeAccess(atPath path: String) -> Result {
        let key = (path as NSString).standardizingPath
        lock.lock()
        let cached = freeGrantedPaths.contains(key)
        lock.unlock()
        if cached {
            let fm = FileManager.default
            if fm.isReadableFile(atPath: key), fm.isWritableFile(atPath: key) {
                return Result(ok: true, code: 1, message: "复用已有 class-13 扩展")
            }
        }

        let result = class13Only(path: key, probeFile: nil,
                                 label: "class-13 免 App Group")
        if result.ok {
            lock.lock()
            freeGrantedPaths.insert(key)
            lock.unlock()
            DiagLog.append("cleaner: class13-free OK \(key) code=\(result.code)")
        } else {
            DiagLog.append("cleaner: class13-free DENIED \(key) "
                           + "code=\(result.code) msg=\(result.message)")
        }
        return result
    }

    /// 只走 class-13 原语，不补 MCM27、不建 app group 租约。
    private static func class13Only(
        path: String,
        probeFile: String?,
        label: String
    ) -> Result {
        var cPath = path.utf8CString
        var code: Int64 = cPath.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return -255 }
            let strict = bad_query(base, false, nil, false)
            if strict != -254 { return strict }
            return bad_query(base, true, nil, false)
        }

        if code < 0 {
            // fix62：TerminalSBX 的 fallback primitive 再走一次。
            // class 13 + partDomain 相对穿越，不需要 app group 容器 ——
            // 这条就是「普通签名 / 免费证书也能拿到扩展」的兜底，两条都真实可跑。
            let groupID = "systemgroup.com.apple.mobilegestaltcache"
            let domain = "../../../../../../../.." + path
            let flags = path.withCString { MCM27RecommendedFlags($0) }
            let explicit = groupID.withCString { gid in
                domain.withCString { dom in
                    MCM27QueryExplicit(13, gid, 3, dom, flags)
                }
            }
            DiagLog.append("channel: class13-explicit=\(explicit) flags=0x\(String(flags, radix: 16))")
            if explicit >= 0 { code = explicit }
        }

        guard code >= 0 else {
            return Result(ok: false, code: code,
                          message: "\(label) 取权失败：\(describe(code))")
        }
        lock.lock()
        retainedHandles.append(code)
        lock.unlock()

        let probePath: String
        if let probeFile = probeFile, !probeFile.isEmpty {
            probePath = (path as NSString).appendingPathComponent(probeFile)
        } else {
            probePath = path
        }
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: probePath),
              fm.isWritableFile(atPath: probePath) else {
            return Result(ok: false, code: code,
                          message: "\(label)：扩展拿到了，但目标仍不可读写。")
        }
        return Result(ok: true, code: code,
                      message: "已获取读写权限（\(label)）。")
    }

    /// 按 bundle id 在本机查容器绝对路径（3105 的低版本做法：不开配对、不建隧道）。
    /// containermanagerd 直接告诉我们这个 App 的容器在哪，返回 nil 表示系统没给。
    static func containerPath(for bundleID: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 1024)
        let rc = bundleID.withCString { bundleC in
            bad_query_lookup_container(bundleC, &buffer, Int32(buffer.count))
        }
        guard rc == 0 else {
            DiagLog.append("lookup: containermanager \(bundleID) rc=\(rc) errno=\(bad_query_last_errno())")
            return nil
        }
        let path = String(cString: buffer)
        guard !path.isEmpty else { return nil }
        DiagLog.append("lookup: containermanager \(bundleID) -> \(path)")
        return path
    }

    private static func describe(_ code: Int64) -> String {
        switch code {
        case -255: return "路径无效。"
        // fix57：-254 是沙盒下 lstat 被挡，不是路径真的不存在。
        // 以前翻成「目标路径不存在」，把用户和排查都带偏了。
        case -254: return "路径被沙盒挡住（不是路径不存在，是探测不到）"
        case -1: return "无法解析 containermanager 符号。"
        case -2: return "无法创建 container query。"
        case -3: return "容器查询被拒绝（系统版本可能已修复此问题）。"
        case -4: return "内核拒绝签发沙盒扩展。"
        case -5: return "无法构造查询路径。"
        default: return "未知错误（\(code)）。"
        }
    }
}
