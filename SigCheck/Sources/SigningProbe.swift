//
//  SigningProbe.swift
//  SigCheck
//
//  把「这次安装实际生效的签名」原样读出来。
//
//  为什么要单独做一个 App 来读：
//  签名身份（application-identifier）是**重签工具在签名那一刻写进包里**的，
//  跟 IPA 里写死的包名完全是两回事。它不在 Info.plist 里，只能从进程自己的
//  code signature 里读 —— 也就是 SecTask 那一套。所以同一个 IPA 用不同证书、
//  不同工具签，装到不同手机上，读出来的签名身份可以完全不同。
//
//  SecTask 是 Security.framework 里的私有符号（没有公开头文件，但一直导出），
//  这里走 dlopen + dlsym，跟 Vellum 里用的方式保持一致：
//  不依赖链接期符号，也不会因为某个系统版本改了导出表就编不过。
//

import Foundation
import CoreFoundation

enum SigningProbe {

    private typealias CreateFn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CopyFn = @convention(c) (UnsafeMutableRawPointer?,
                                               CFString,
                                               UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

    /// 读一条 entitlement 的原始值（字符串化）。
    static func entitlement(_ key: String) -> String {
        guard !key.isEmpty else { return "" }
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security",
                                  RTLD_LAZY) else { return "" }
        guard let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
              let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement") else { return "" }
        let create = unsafeBitCast(createSym, to: CreateFn.self)
        let copy = unsafeBitCast(copySym, to: CopyFn.self)

        // nil allocator = 用默认分配器。
        guard let task = create(nil) else { return "" }
        guard let raw = copy(task, key as CFString, nil) else { return "" }
        let value = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue()
        return describe(value)
    }

    private static func describe(_ value: AnyObject) -> String {
        if let text = value as? String { return text }
        if let list = value as? [String] { return list.joined(separator: ",") }
        if let number = value as? NSNumber {
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        return ""
    }

    // MARK: - 汇总

    struct Snapshot {
        var appID = ""              // application-identifier，形如 TEAMID.bundle.id
        var appIDBundle = ""        // 去掉 TeamID 前缀后的部分
        var bundleID = ""           // Info.plist 里的 CFBundleIdentifier
        var team = ""
        var keychain = ""
        var siri = false
        var mcm = false
        var getTaskAllow = ""
        var betaReports = ""
        var aps = ""
        var appGroups = ""

        var wildcard: Bool {
            appIDBundle == "*" || appIDBundle.hasSuffix(".*") || appID.hasSuffix(".*")
        }
        var match: Bool {
            !appIDBundle.isEmpty && !bundleID.isEmpty && appIDBundle == bundleID
        }
        var certKind: String {
            if getTaskAllow == "true" {
                return "开发签名（个人团队 / 免费 Apple ID）"
            }
            if !betaReports.isEmpty && betaReports != "false" {
                return "App Store / TestFlight 签名"
            }
            return "企业 / AdHoc 签名（全能签一类）"
        }
        /// hotd0g（siriactionsd 那条 XPC）有没有可能在这份签名下跑起来。
        var hotd0gViable: Bool {
            !appID.isEmpty && !wildcard && match && (siri || mcm)
        }

        var verdict: String {
            if appID.isEmpty {
                return Lang.t(
                    "读不到 application-identifier —— 这份安装的签名残缺，"
                        + "系统不会把这台进程当成「有身份的 App」，任何跨进程请求都会被拒。",
                    "application-identifier is missing — this install has a broken signature. "
                        + "The system will not treat this process as an identified app, "
                        + "so every cross-process request is rejected."
                )
            }
            if wildcard {
                return Lang.t(
                    "签名用的是通配符 App ID（\(appID)）。"
                        + "能装能跑，但 SiriKit 只认显式 App ID，hotd0g 一定会被拒。",
                    "The signature uses a wildcard App ID (\(appID)). "
                        + "It installs and runs, but SiriKit only accepts explicit App IDs, "
                        + "so hotd0g is always rejected."
                )
            }
            if !match {
                return Lang.t(
                    "签名身份（\(appIDBundle)）与 App 包名（\(bundleID)）不一致。"
                        + "系统按签名身份认人，Siri 那条 XPC 会直接断连。",
                    "Signing identity (\(appIDBundle)) does not match the bundle id (\(bundleID)). "
                        + "The system identifies apps by signing identity, so the Siri XPC connection is dropped."
                )
            }
            if !siri && !mcm {
                return Lang.t(
                    "签名没带 com.apple.developer.siri，也没有 MCM 身份。"
                        + "hotd0g 在 daemon 门口就被拒，所有路径必然超时。",
                    "The signature has neither com.apple.developer.siri nor an MCM identity. "
                        + "hotd0g is rejected at the daemon, so every path eventually times out."
                )
            }
            if !siri {
                return Lang.t(
                    "App ID 一致，但没有 Siri 能力；只能走 MobileHouseArrest（覆盖不到别的 App 的壁纸库）。",
                    "The App ID matches but there is no Siri entitlement; only MobileHouseArrest works, "
                        + "which cannot reach other apps' wallpaper stores."
                )
            }
            return Lang.t(
                "签名体检通过：App ID 一致 + 带 Siri 能力。",
                "Signature check passed: App ID matches and the Siri entitlement is present."
            )
        }

        var advice: String {
            if appID.isEmpty {
                return Lang.t(
                    "用全能签等工具重新签一次，勾上 Siri 能力。",
                    "Re-sign with a tool such as QuanNengQian and enable the Siri entitlement."
                )
            }
            if wildcard {
                return Lang.t(
                    "换成显式 App ID（与包名一致）后重签，别用 TEAM.* 这种通配符。",
                    "Re-sign with an explicit App ID that matches the bundle id — never TEAM.* wildcards."
                )
            }
            if !match {
                return Lang.t(
                    "签名时不要勾「修改 Bundle ID」。要么别改包名，要么把 App ID 改成与包名一致。",
                    "Do not tick the Modify Bundle ID option when signing. Either keep the bundle id "
                        + "or set the App ID to match it."
                )
            }
            if !siri {
                return Lang.t(
                    "换一份带 Siri 能力的证书 / 描述文件重签。免费 Apple ID 的个人团队不支持 Siri 能力，"
                        + "这是最常见的原因。",
                    "Re-sign with a certificate / profile that carries the Siri entitlement. "
                        + "Free Apple ID personal teams never get it — that is the usual cause."
                )
            }
            return Lang.t(
                "这份签名满足条件，剩下的就是系统版本和设备层面的事了。",
                "This signature is fine; anything left is about the iOS version and the device."
            )
        }
    }

    static func snapshot() -> Snapshot {
        var s = Snapshot()
        s.appID = entitlement("application-identifier")
        s.team = entitlement("com.apple.developer.team-identifier")
        s.bundleID = Bundle.main.bundleIdentifier ?? ""
        s.keychain = entitlement("keychain-access-groups")
        s.getTaskAllow = entitlement("get-task-allow")
        s.betaReports = entitlement("beta-reports-active")
        s.aps = entitlement("aps-environment")
        s.appGroups = entitlement("com.apple.security.application-groups")

        let siriValue = entitlement("com.apple.developer.siri")
        s.siri = !siriValue.isEmpty && siriValue != "false" && siriValue != "0"
        let mcmValue = entitlement("com.apple.mobile.MobileHouseArrest")
        s.mcm = !mcmValue.isEmpty && mcmValue != "false" && mcmValue != "0"

        if let dot = s.appID.firstIndex(of: ".") {
            let next = s.appID.index(after: dot)
            if next < s.appID.endIndex {
                s.appIDBundle = String(s.appID[next...])
            }
        }
        return s
    }

    // MARK: - 全部权限（1.2）

    /// 读出这次签名里的**全部** entitlements，按 key 排序返回。
    ///
    /// 主来源是 App 自己可执行文件里的 code signature：
    /// Mach-O → `LC_CODE_SIGNATURE` → SuperBlob → type 5 的 entitlements blob（XML plist）。
    /// 这条路径不依赖任何私有符号，签进去什么就原样读什么。
    /// 读不到时回落到 `embedded.mobileprovision` 里的 Entitlements —— 那正是签名工具
    /// 注入的那一份（App ID 被过滤后的结果），至少能看个全貌。
    static func allEntitlements() -> [(String, String)] {
        let dict = entitlementsFromCodeSignature() ?? entitlementsFromProfile()
        guard let d = dict, !d.isEmpty else { return [] }
        return d.keys.sorted().map { ($0, stringify(d[$0])) }
    }

    private static func entitlementsFromCodeSignature() -> [String: Any]? {
        guard let path = Bundle.main.executablePath,
              let data = FileManager.default.contents(atPath: path),
              let xml = entitlementBlob(in: data) else { return nil }
        return plistDict(xml)
    }

    /// 从 Mach-O（含 fat 头）里挖出 entitlements 那段 XML。
    private static func entitlementBlob(in file: Data) -> Data? {
        var slice = 0
        if let magic = be32(file, 0), magic == 0xCAFEBABE || magic == 0xCAFEBABF {
            let count = Int(be32(file, 4) ?? 0)
            if count > 0 && count < 64 {
                for i in 0..<count {
                    let entry = 8 + i * 20
                    guard let cpu = be32(file, entry),
                          let offset = be32(file, entry + 8) else { break }
                    if cpu == 0x0100000C {            // arm64
                        slice = Int(offset)
                        break
                    }
                    if i == 0 { slice = Int(offset) }
                }
            }
        }

        guard let magic = le32(file, slice), magic == 0xFEEDFACF else { return nil }
        let ncmds = Int(le32(file, slice + 16) ?? 0)
        guard ncmds > 0, ncmds < 4096 else { return nil }

        var cursor = slice + 32
        var signatureStart = -1
        for _ in 0..<ncmds {
            guard let cmd = le32(file, cursor),
                  let size = le32(file, cursor + 4),
                  size >= 8 else { return nil }
            if cmd == 0x1D, let offset = le32(file, cursor + 8) {   // LC_CODE_SIGNATURE
                signatureStart = slice + Int(offset)
            }
            cursor += Int(size)
        }
        guard signatureStart >= 0,
              be32(file, signatureStart) == 0xFADE0CC0 else { return nil }

        let count = Int(be32(file, signatureStart + 8) ?? 0)
        guard count > 0, count < 64 else { return nil }
        for i in 0..<count {
            let index = signatureStart + 12 + i * 8
            guard let type = be32(file, index),
                  let offset = be32(file, index + 4) else { return nil }
            guard type == 5 else { continue }                     // 5 = entitlements
            let blob = signatureStart + Int(offset)
            guard be32(file, blob) == 0xFADE7171,
                  let length = be32(file, blob + 4),
                  length > 8 else { return nil }
            let start = blob + 8
            let end = start + Int(length) - 8
            guard end <= file.count, start < end else { return nil }
            return file.subdata(in: (file.startIndex + start)..<(file.startIndex + end))
        }
        return nil
    }

    /// 回落：embedded.mobileprovision（CMS 包裹，里面是一段 XML plist）。
    private static func entitlementsFromProfile() -> [String: Any]? {
        var candidates: [String] = []
        if let bundled = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") {
            candidates.append(bundled)
        }
        candidates.append((Bundle.main.bundlePath as NSString)
            .appendingPathComponent("embedded.mobileprovision"))

        for path in candidates {
            guard let data = FileManager.default.contents(atPath: path),
                  let xml = xmlSlice(in: data),
                  let dict = plistDict(xml),
                  let ent = dict["Entitlements"] as? [String: Any],
                  !ent.isEmpty else { continue }
            return ent
        }
        return nil
    }

    private static func xmlSlice(in data: Data) -> Data? {
        let bytes = [UInt8](data)
        let open = Array("<?xml".utf8)
        let close = Array("</plist>".utf8)
        guard let start = firstIndex(of: open, in: bytes, from: 0),
              let end = firstIndex(of: close, in: bytes, from: start) else { return nil }
        return Data(bytes[start..<(end + close.count)])
    }

    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8], from: Int) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        var i = max(0, from)
        while i + needle.count <= haystack.count {
            var hit = true
            for j in 0..<needle.count where haystack[i + j] != needle[j] {
                hit = false
                break
            }
            if hit { return i }
            i += 1
        }
        return nil
    }

    private static func plistDict(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data,
                                                     options: [],
                                                     format: nil)) as? [String: Any]
    }

    // MARK: - 字节读取（Mach-O 是小端，code signature 是大端）

    private static func byte(_ data: Data, _ index: Int) -> UInt32? {
        guard index >= 0, index + 1 <= data.count else { return nil }
        return UInt32(data[data.startIndex + index])
    }

    private static func be32(_ data: Data, _ index: Int) -> UInt32? {
        guard let a = byte(data, index), let b = byte(data, index + 1),
              let c = byte(data, index + 2), let d = byte(data, index + 3) else { return nil }
        return (a << 24) | (b << 16) | (c << 8) | d
    }

    private static func le32(_ data: Data, _ index: Int) -> UInt32? {
        guard let a = byte(data, index), let b = byte(data, index + 1),
              let c = byte(data, index + 2), let d = byte(data, index + 3) else { return nil }
        return (d << 24) | (c << 16) | (b << 8) | a
    }

    private static func stringify(_ value: Any?) -> String {
        guard let v = value else { return "" }
        if let text = v as? String { return text }
        if let number = v as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        if let list = v as? [Any] {
            return list.map { stringify($0) }.joined(separator: ", ")
        }
        if let dict = v as? [String: Any] {
            let body = dict.keys.sorted()
                .map { "\($0)=\(stringify(dict[$0]))" }
                .joined(separator: ", ")
            return "{\(body)}"
        }
        return "\(v)"
    }
}
