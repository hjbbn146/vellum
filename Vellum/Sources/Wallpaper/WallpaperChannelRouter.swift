//
//  WallpaperChannelRouter.swift
//  Vellum
//
//  fix62：把「现有 + 新增」的全部漏洞通道收进一张注册表，
//  按设备号算优先级，按运行模式调度。
//
//  设计红线：
//   · 所有通道都要被真实尝试，不允许静默跳过（不可用也要留一条结果和原因）；
//   · 默认（active == nil）时取权行为与 fix61 完全一致，其他功能不受影响；
//   · 每个通道结束必须还原 app group 的 Caches 租约，否则后面全断链；
//   · 兼容模式成功即停，完整模式跑完全部再统一重启（转菊花）。
//

import Foundation
// build254：hotd0g 的扩展校验要用 POSIX access(2)。
import Darwin

// MARK: - 版本形态

enum VellumEdition: String {
    case free
    case paid

    /// Info.plist 的 VellumEdition 由打包脚本写入。
    /// 没写 = 完整包（付费版），保持旧行为。
    static var current: VellumEdition {
        let raw = Bundle.main.object(forInfoDictionaryKey: "VellumEdition") as? String
        if let raw = raw, let edition = VellumEdition(rawValue: raw) { return edition }
        return .paid
    }

    /// fix64：从这一版起**不再分普通版 / 付费版**，只出一个完整包
    /// （隧道插件与桌面小组件都在里面）。所以 `paid` 这个名字只留着当
    /// rawValue 兼容老日志，界面上必须说「完整包」——
    /// 否则用户看到「付费版（付费证书）」会误以为自己需要付费证书。
    var title: String {
        switch self {
        case .free: return "精简版（无回环隧道插件）"
        case .paid: return "完整包（全部通道）"
        }
    }

    var note: String {
        switch self {
        case .free: return "去掉了 Network Extension 插件；本机漏洞通道照常可用，回环隧道通道不可用。"
        case .paid: return "带完整插件，所有通道都可用。是否需要回环隧道由设备与系统版本自动决定，不需要额外证书。"
        }
    }
}

// MARK: - 运行模式

enum WallpaperRunMode: String, CaseIterable, Codable, Identifiable {
    case compatible
    case full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .compatible: return "兼容模式（默认）"
        case .full: return "完整模式"
        }
    }

    var detail: String {
        switch self {
        case .compatible: return "从最新漏洞开始按优先级依次尝试，当前通道导入失败自动切下一条，成功即停。"
        case .full: return "依次走完全部通道，不因成功或失败中断，全部结束后统一触发重启（转菊花）。"
        }
    }

    static let storageKey = "vellum.wallpaper.runMode"

    static var current: WallpaperRunMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: storageKey),
               let mode = WallpaperRunMode(rawValue: raw) {
                return mode
            }
            return .compatible
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: storageKey) }
    }

    static var isDefault: Bool {
        UserDefaults.standard.object(forKey: storageKey) == nil
    }

    static func resetToDefault() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
}

// MARK: - 单次通道结果

struct ChannelAttemptResult {
    let channel: WallpaperChannel
    let ok: Bool
    let confirmedCount: Int
    let reason: String
}

struct ChannelProbeOutcome {
    let channel: WallpaperChannel
    let ok: Bool
    let detail: String
}

// MARK: - 通道注册表

enum WallpaperChannel: String, CaseIterable, Codable, Identifiable {
    /// ★ build254（老板 2026-12-12）：hotd0g —— 新的沙盒逃逸。
    /// 只用普通 App 权限（siriactionsd XPC + 消费 sandbox extension），
    /// 不需要 entitlement / 企业证书 / ITunes 配对 / 回环隧道。
    case hotd0g
    /// 新漏洞普通版主通道：worse_query class-7，flags 按设备自适应。
    case worseQueryFree
    /// 新漏洞普通版备用：class-13 part-domain traversal，不需要 app group。
    case class13Free
    /// 今天已完成的付费证书通道：MCM27 class-7 租约 + class-2 回退。
    case paidMCM27
    /// 回环设备：内置 NE 隧道 + 配对 + AirTraffic。
    case loopbackTunnel
    /// 新附带能力：containermanagerd iterate 直接列容器（比扫 inode 快）。
    case containerEnumeration
    /// 现有能力：fsgetpath 暴力枚举 inode 找容器。
    case pathleakInode
    /// 老 bad_query class-13（27.2 起被封，仍保留尝试并记原因）。
    case badQueryLegacy
    /// AirTraffic / atc 直写（协议层可能 rc=0 但不落盘，必须回读确认）。
    case airTrafficDirect
    /// class-2 回退：临时挪自身 Library 建 Caches symlink。
    case class2Fallback
    /// 内核直刷（iOS 17/18）：3106 内核链脱沙盒后直接写，免配对/免隧道/免签名要求。
    case kernelDirect

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hotd0g: return "hotd0g 沙盒逃逸"
        case .worseQueryFree: return "新漏洞 · 普通版主通道"
        case .class13Free: return "新漏洞 · 普通版备用（免 App Group）"
        case .paidMCM27: return "付费证书通道"
        case .loopbackTunnel: return "回环设备"
        case .containerEnumeration: return "容器类枚举 + 直写"
        case .pathleakInode: return "inode 枚举 + 直写"
        case .badQueryLegacy: return "老 bad_query class-13"
        case .airTrafficDirect: return "AirTraffic / atc 直写"
        case .class2Fallback: return "class-2 回退"
        case .kernelDirect: return "内核直刷（iOS 17/18）"
        }
    }

    var primitive: String {
        switch self {
        case .hotd0g:
            return "siriactionsd resolveBookmarkData（漏审）+ PhotosFileProvider / LocalStorage 穿越 + consume 扩展；不需要任何 entitlement"
        case .worseQueryFree:
            return "class 7 / part 3 / Caches symlink；flags 按系统版本与路径自适应"
        case .class13Free:
            return "class 13 + partDomain 相对穿越；不需要 app group 容器"
        case .paidMCM27:
            return "class 7 租约（MCM27LastLink）+ class 2 兜底"
        case .loopbackTunnel:
            return "NETunnelProvider 回环 + 配对文件 + Diagnostics Relay"
        case .containerEnumeration:
            return "container_query_iterate_results_sync 列容器 + class 7 取权"
        case .pathleakInode:
            return "statfs + fsgetpath(inode) 枚举容器 + class 7 取权"
        case .badQueryLegacy:
            return "bad_query(path, false/true, nil, false)"
        case .airTrafficDirect:
            return "AirTraffic 同步写 + 落盘回读 canary"
        case .class2Fallback:
            return "自身 Library 临时改名 + class 2 / part 3"
        case .kernelDirect:
            return "3106 内核读写链 + 脱沙盒，进程已无沙盒限制后直接写"
        }
    }

    var dependency: String {
        switch self {
        case .hotd0g:
            return "iOS 15.0–27.3 RC；免 entitlement / 免企业证书 / 免配对 / 免隧道，Apple ID 自签可用"
        case .worseQueryFree, .paidMCM27, .containerEnumeration, .pathleakInode:
            return "需要系统分配了 app group 容器（付费证书更容易有）"
        case .class13Free, .badQueryLegacy, .class2Fallback:
            return "不依赖 app group，普通签名可用"
        case .loopbackTunnel:
            return "需要 Network Extension 插件 + 配对文件（付费证书）"
        case .airTrafficDirect:
            return "需要回环隧道或配对通道"
        case .kernelDirect:
            return "仅 iOS 17.0–18.7.1、iPhone XS～16；免配对/免隧道/免签名要求"
        }
    }

    var needsLoopback: Bool {
        self == .loopbackTunnel || self == .airTrafficDirect
    }

    var usesLocalGrant: Bool {
        !needsLoopback
    }

    /// ★ build250（老板 2026-12-05）：这条通道**真正用的取权原语**。
    ///
    ///   10 条通道里，实际只有 4 套原语：
    ///     · mcm27   —— class-7 租约（worseQuery / 付费证书 / 容器类枚举 / inode 枚举 / class-2 兜底 共 5 条都在调它）；
    ///     · class13 —— class-13 partDomain 相对穿越（2 条）；
    ///     · loopback—— 回环隧道 / AirTraffic（2 条，没有 NE 插件时必然失败）；
    ///     · kernel  —— 内核直刷（1 条，仅 iOS 17–18.7.1）。
    ///   所以「10 种写入方式都失败」从来不是 10 个不同原因。
    ///   更深一层：同一套原语连续失败会把这个进程的 class 额度烧到熔断（-7），
    ///   越往后越必然失败 —— 完整模式（10 条全跑）因此比兼容模式更容易「全军覆没」。
    ///   调度器据此在「同一原语已经真实失败」时不再重复烧额度（见 applyTendies）。
    var primitiveKind: GrantPrimitive {
        switch self {
        case .hotd0g:
            return .hotd0g
        case .worseQueryFree, .paidMCM27, .containerEnumeration,
             .pathleakInode, .class2Fallback:
            return .mcm27
        case .class13Free, .badQueryLegacy:
            return .class13
        case .loopbackTunnel, .airTrafficDirect:
            return .loopback
        case .kernelDirect:
            return .kernel
        }
    }

    /// ★ build254（老板 2026-12-12）：这条是不是「旧沙盒逃逸」。
    /// 旧通道**代码全部保留、不删除**，但在壁纸导入里默认禁用，
    /// 由 hotd0g 一条通道接管兼容模式 / 完整模式。
    var isLegacyEscape: Bool { self != .hotd0g }

    var legacyDisabled: Bool {
        isLegacyEscape && WallpaperChannelPreference.legacyEscapesDisabled
    }
}

/// 取权原语（多个「通道」共用同一套原语时，一个失败 = 后面必然一起失败）。
enum GrantPrimitive: String {
    case hotd0g = "hotd0g 沙盒逃逸"
    case mcm27 = "class-7 租约"
    case class13 = "class-13 穿越"
    case loopback = "回环 / AirTraffic"
    case kernel = "内核直刷"
}

// MARK: - 设备事实与优先级

enum VellumDeviceClass: String {
    case legacy
    case mainstream
    case modern
    case unknown

    var title: String {
        switch self {
        case .legacy: return "老机型档（iPhone 12 及更早 / A14 以前）"
        case .mainstream: return "主流机型档（iPhone 13 ~ 17 系列）"
        case .modern: return "新机型档（iPhone 18 / 19 系列及以后）"
        case .unknown: return "未识别机型"
        }
    }
}

struct DeviceChannelProfile {
    let productType: String
    let deviceClass: VellumDeviceClass
    let osMajor: Int
    let osMinor: Int
    let osPatch: Int
    let hasAppGroup: Bool
    let hasTunnelExtension: Bool
    let hasProvision: Bool
    let groupID: String
    let edition: VellumEdition

    static func current() -> DeviceChannelProfile {
        var facts: [String: String] = [:]
        let raw = String(cString: MCM27DeviceFacts())
        for pair in raw.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                facts[String(kv[0])] = String(kv[1])
            }
        }
        let parts = (facts["os"] ?? "0.0.0").split(separator: ".").map { Int($0) ?? 0 }
        let major = parts.count > 0 ? parts[0] : 0
        let minor = parts.count > 1 ? parts[1] : 0
        let patch = parts.count > 2 ? parts[2] : 0
        let product = facts["productType"] ?? "unknown"
        return DeviceChannelProfile(
            productType: product,
            deviceClass: classify(product),
            osMajor: major,
            osMinor: minor,
            osPatch: patch,
            hasAppGroup: facts["appGroup"] == "yes",
            hasTunnelExtension: facts["tunnel"] == "yes",
            hasProvision: facts["provision"] == "yes",
            groupID: facts["groupId"] ?? "",
            edition: VellumEdition.current
        )
    }

    private static func classify(_ product: String) -> VellumDeviceClass {
        guard product.hasPrefix("iPhone") else { return .unknown }
        let digits = String(product.dropFirst("iPhone".count).prefix(while: { $0.isNumber }))
        guard let gen = Int(digits), gen > 0 else { return .unknown }
        if gen <= 12 { return .legacy }
        if gen <= 17 { return .mainstream }
        return .modern
    }

    var osText: String {
        "iOS \(osMajor).\(osMinor).\(osPatch)"
    }

    /// 基线顺序（老板定）：hotd0g → 新漏洞普通版 → 付费证书通道 → 回环设备 → 其余漏洞通道。
    static let baseline: [WallpaperChannel] = [
        .hotd0g,
        .worseQueryFree,
        .class13Free,
        .paidMCM27,
        .loopbackTunnel,
        .containerEnumeration,
        .pathleakInode,
        .badQueryLegacy,
        .airTrafficDirect,
        .class2Fallback,
        .kernelDirect,
    ]

    /// 返回（按顺序排好的通道，规则命中逐条说明）。
    /// 设备号真的参与决策：机型档 + 系统版本 + 有无 group + 签名形态共同决定第一顺位。
    func orderedChannels() -> ([WallpaperChannel], [String]) {
        var order = DeviceChannelProfile.baseline
        var reasons: [String] = []
        reasons.append("基线：新漏洞普通版(1,2) → 付费证书通道(3) → 回环设备(4) → 其余漏洞通道(5~10)。")

        // R0 · 内核直刷：iOS 17.0–18.7.1 且机型在偏移表内（iPhone XS～16）时排第 1。
        //   这是这几代系统上唯一免配对/免隧道/免签名的路，Drift 3.3.5 起正式开放。
        //   前置判定在 KernelDirectPremise 里，不在表内的设备直接不把它提到前面
        //   （仍留在序列末尾，真跑到会给出「机型不支持」的人话原因）。
        let kdPremise = KernelDirectPremise.evaluate(
            version: "\(osMajor).\(osMinor).\(osPatch)")
        if kdPremise.ready {
            order = DeviceChannelProfile.first(order, .kernelDirect)
            reasons.append("R0 命中：iOS \(osMajor).\(osMinor).\(osPatch) 机型 \(productType) 在内核直刷支持表内 → 内核直刷提到第 1。")
        } else {
            order = DeviceChannelProfile.tail(order, [.kernelDirect])
            reasons.append("R0 未命中：\(kdPremise.reason) → 内核直刷降到末位。")
        }

        // R1 · 有没有 app group：这是「普通签名能不能用 class-7」的分水岭。
        if !hasAppGroup {
            order = DeviceChannelProfile.first(order, .class13Free)
            reasons.append("R1 命中：没有 app group 容器 → class-13 独立穿越提到第 1（class-7 必须要有 group 才能签租约）。")
        } else {
            reasons.append("R1 未命中：有 app group（\(groupID.isEmpty ? "已分配" : groupID)），class-7 租约可用。")
        }

        // R2 · 系统版本：27.2 起 class-13 的 partDomain ".." 校验被补上。
        if osMajor >= 27 && osMinor >= 2 {
            order = DeviceChannelProfile.tail(order, [.class13Free, .badQueryLegacy])
            reasons.append("R2 命中：\(osText) 已封堵 class-13 相对穿越 → 两条 class-13 通道降到末尾，class-7 租约优先。")
        } else if osMajor == 27 {
            order = DeviceChannelProfile.first(order, .class13Free)
            reasons.append("R2 命中：\(osText) 上 class-13 尚未封堵 → 免 app group 的 class-13 通道提前。")
        } else if osMajor == 26 {
            reasons.append("R2 命中：\(osText) 走 altFlags(0x0000000800000000) 变体，主通道保持第 1，class-2 提前可用。")
            order = DeviceChannelProfile.bringForward(order, .class2Fallback, to: 2)
        } else {
            reasons.append("R2 未命中：\(osText) 不在 26/27 档，沿用基线顺序。")
        }

        // R3 · 设备号：机型档决定「第一顺位」到底落在哪条通道。
        switch deviceClass {
        case .legacy:
            if osMajor >= 27 {
                order = DeviceChannelProfile.first(order, .class13Free)
                reasons.append("R3 命中：\(deviceClass.title) + \(osText) → 第一顺位给 class-13（老机型在 27 上 class-7 常被拒，且不依赖 group）。")
            } else {
                reasons.append("R3 命中：\(deviceClass.title) + \(osText) → 保留主通道第 1，老机型没有额外加权。")
            }
        case .mainstream:
            if hasAppGroup && !(osMajor >= 27 && osMinor >= 2) {
                order = DeviceChannelProfile.first(order, .worseQueryFree)
                reasons.append("R3 命中：\(deviceClass.title) + \(osText) + 有 group → 第一顺位给新漏洞普通版主通道（worse_query class-7）。")
            } else {
                reasons.append("R3 命中：\(deviceClass.title)，但 group / 系统版本不满足主通道最优条件 → 不强行抢第 1。")
            }
        case .modern:
            if osMajor >= 27 && osMinor >= 2 {
                order = DeviceChannelProfile.first(order, .paidMCM27)
                reasons.append("R3 命中：\(deviceClass.title) + \(osText) → 第一顺位给付费证书通道（27.2 只有 class-7 租约稳）。")
            } else {
                reasons.append("R3 命中：\(deviceClass.title) + \(osText) → 保留按系统版本算出的顺序。")
            }
        case .unknown:
            reasons.append("R3 未命中：机型未识别，不参与加权（不编造没有证据的结论）。")
        }

        // R4 · 签名形态 / 版本包：普通版没有 NE 插件，回环通道仍保留但会记「本包不可用」。
        if edition == .free || !hasTunnelExtension {
            reasons.append("R4 命中：\(edition == .free ? "普通版" : "本包无隧道扩展") → 回环设备 / AirTraffic 两条仍留在序列里真实尝试并记原因，不静默跳过。")
        } else {
            reasons.append("R4 未命中：付费版且带隧道扩展，回环设备通道可用。")
        }

        // R5 ·  provisioning profile：有 = 更可能拿到系统真分配的 group。
        if hasProvision && hasAppGroup {
            reasons.append("R5 命中：带 embedded.mobileprovision 且 group 已分配 → 付费证书通道按基线保持第 3 之前的可用位。")
        } else if !hasProvision {
            reasons.append("R5 命中：没有 embedded.mobileprovision（免费证书 / TrollStore 常见）→ 优先走不依赖 group 的通道。")
        } else {
            reasons.append("R5 未命中：带描述文件但没拿到 group 容器，以 R1 结论为准。")
        }

        // fix78 · R6（老板 2026-11-11 定案）：主壁纸导入一律从最新漏洞开始。
        // 上面 R1/R2/R3 会按设备事实把 .class13Free / .paidMCM27 抢到第 1
        // （无 app group、27.x 未封堵、modern + 27.2 等），但老板明确要求
        // 「以最新的那个漏洞开始，没导入成功的话就切换下一个。用最新的，
        //   从最新的开始」。所以在所有设备规则算完之后，强制把 WorseQuery
        // （fix68 最新原语）放回第 1；兼容模式本来就是「失败自动切下一条、
        // 成功即停」，第 2 位起仍按上面的设备自适应顺序，不浪费已有决策。
        order = DeviceChannelProfile.first(order, .worseQueryFree)
        reasons.append("R6 命中：壁纸导入强制从最新漏洞（WorseQuery / worse_query class-7）开始；"
                       + "这条失败后兼容模式自动切下一条，第 2 位起仍按设备规则排序。")

        // R7 · 老板 2026-11-17 定案：WQ（WorseQuery）是第 1 优先，但它有版本上限
        // —— 「支持 iOS 27.3 Beta 1 之前的都可以」。超出这一档的系统不再强行抢第一，
        // 否则会拿着一个已知失效的原语反复取权，白白消耗 class 额度（还可能连累
        // 后面的通道一起吃 -7 熔断）。
        if osMajor >= 28 || (osMajor == 27 && osMinor >= 4) {
            order = DeviceChannelProfile.tail(order, [.worseQueryFree])
            reasons.append("R7 命中：\(osText) 超出 WorseQuery 支持范围（≤ iOS 27.3 beta1）→ 不再强制第 1，"
                           + "改由版本规则决定。")
        } else {
            reasons.append("R7 未命中：\(osText) 在 WorseQuery 支持范围内（≤ iOS 27.3 beta1）→ 保持第 1。")
        }

        // R8 · 老板 2026-11-17 定案：检测到 iOS 26 / iOS 18 时，直接用它自己那一版
        // 的沙盒逃逸通道，排到第 2 —— 「哪一个漏洞优先取决于用户的系统版本」。
        //   · iOS 26：class-2 回退（临时挪自身 Library 建 Caches symlink）没被补掉，
        //     比绕去 27 的原语稳，命中率最高。
        //   · iOS 18 及以下：class-13 相对穿越 + class-2 都还能用，两条一起顶上去。
        if osMajor == 26 {
            order = DeviceChannelProfile.bringForward(order, .class2Fallback, to: 1)
            order = DeviceChannelProfile.bringForward(order, .class13Free, to: 2)
            reasons.append("R8 命中：\(osText) → class-2 回退提到第 2、class-13 提到第 3（两条在该版本都未被封堵）。")
        } else if osMajor <= 18 {
            order = DeviceChannelProfile.bringForward(order, .class13Free, to: 1)
            order = DeviceChannelProfile.bringForward(order, .class2Fallback, to: 2)
            reasons.append("R8 命中：\(osText) → class-13 提到第 2、class-2 提到第 3（老系统上这两条最稳）。")
        } else {
            reasons.append("R8 未命中：\(osText) 不属于 iOS 26 / ≤18 档，保持上面的顺序。")
        }

        // R9 · 老板 2026-11-17 定案：需要回环设备才能导入的那条「稍微往后排」。
        // 理由：现在已经有**不需要回环**的通道（WorseQuery 等）能直接导入，
        // 回环那条要 NE 插件 + 配对文件，属于优先级最低的兜底 —— 保留在序列里
        // 真实尝试并记原因，不再静默跳过。
        order = DeviceChannelProfile.tail(order, [.loopbackTunnel, .airTrafficDirect])
        reasons.append("R9 命中：需要回环设备的两条（回环设备 / AirTraffic）降到末尾 —— "
                       + "已有免回环通道可直接导入，它们是最后兜底。")

        // R10 · ★ build254（老板 2026-12-12）：旧沙盒逃逸在壁纸导入里全部禁用。
        //
        //   老板原话：「把这个工具里面的兼容模式和完整模式里面的那些沙盒逃逸漏洞
        //   给先禁用掉，不是删除，只是禁用掉，然后用这个最新的沙盒逃逸漏洞。」
        //
        //   所以：旧通道的代码、枚举、原语**一个都没删**，只是不再进调度队列；
        //   设置页留了一个开关，hotd0g 万一在这台机器上不灵，可以临时把旧通道放回
        //   （排在第 1 位之后，顺序沿用上面 R0–R9 算出来的结果）。
        //
        // ★ build258（老板 2026-12-12 明确要求）：**去掉自动回退**。
        //   原话：「不要再用那个 WQ 漏洞了，我现在要用这一个。」所以队列就只留
        //   hotd0g 一条 —— 而且真机上把旧通道全试了一遍（见日志）：
        //   class-7 是 `-6 内核拒绝下发沙盒扩展令牌`，class-13 是 `-3 容器查询被拒绝`，
        //   在 iOS 27.0.1 上本来就已经全废，留着只会拖慢并产生噪音。
        if WallpaperChannelPreference.legacyEscapesDisabled {
            // ★ build284：这里的「只跑 hotd0g」有一个前提——本机签名真的够资格。
            //
            // 老板禁用的是「hotd0g 试过、失败之后偷偷回退到旧漏洞」，那种回退会
            // 把 hotd0g 的真实问题掩盖掉。但「签名根本拿不到 Siri / 身份不一致」
            // 不是试出来的结果，是**安装那一刻就确定的环境事实**：这类机器上
            // hotd0g 连门都进不去，把队列锁死成一条等于让导入 100% 失败。
            // 所以这里只做环境前置判定：签名不合格 → 把旧通道放回队列兜底，
            // 并在日志里写明原因；签名合格 → 照旧只用 hotd0g。
            let sign = Hotd0g.signingInfo()
            if !sign.hotd0gViable {
                order = [.hotd0g] + order.filter { $0 != .hotd0g }
                reasons.append("R10 命中：旧沙盒逃逸已禁用，但本机签名不具备 hotd0g 准入"
                               + "（\(sign.verdict)）→ 已自动把旧通道放回队列兜底；"
                               + "换一份带 Siri 能力的显式 App ID 签名后会自动恢复只用 hotd0g。")
            } else {
                order = [.hotd0g]
                reasons.append("R10 命中：只用 hotd0g（旧沙盒逃逸已禁用，代码保留未删除）→ "
                               + "兼容 / 完整模式都只跑这一条通道。")
            }
        } else {
            order = [.hotd0g] + order.filter { $0 != .hotd0g }
            reasons.append("R10 未命中：用户打开了「允许旧沙盒逃逸兜底」→ hotd0g 排第 1，"
                           + "旧通道按 R0–R9 的顺序排在后面。")
        }

        return (order, reasons)
    }

    private static func first(_ list: [WallpaperChannel], _ item: WallpaperChannel) -> [WallpaperChannel] {
        var out = list.filter { $0 != item }
        out.insert(item, at: 0)
        return out
    }

    private static func tail(_ list: [WallpaperChannel], _ items: [WallpaperChannel]) -> [WallpaperChannel] {
        var out = list.filter { !items.contains($0) }
        for item in items where list.contains(item) { out.append(item) }
        return out
    }

    private static func bringForward(_ list: [WallpaperChannel], _ item: WallpaperChannel,
                                     to index: Int) -> [WallpaperChannel] {
        var out = list.filter { $0 != item }
        let at = min(max(index, 0), out.count)
        out.insert(item, at: at)
        return out
    }

    /// 详细报告：设备号怎么算出这个顺序，逐条列清楚，方便老板查看。
    func reportText(mode: WallpaperRunMode,
                    probe: [ChannelProbeOutcome]? = nil) -> String {
        let (order, rules) = orderedChannels()
        var lines: [String] = []
        lines.append("Vellum fix62 · 通道与优先级报告")
        lines.append("生成时间：\(Date())")
        lines.append("")
        lines.append("【设备事实】")
        lines.append("机型：\(productType)（\(deviceClass.title)）")
        lines.append("系统：\(osText)")
        lines.append("版本包：\(edition.title)")
        lines.append("app group：\(hasAppGroup ? "有" : "没有")\(groupID.isEmpty ? "" : "（\(groupID)）")")
        lines.append("隧道扩展：\(hasTunnelExtension ? "有" : "没有")")
        lines.append("embedded.mobileprovision：\(hasProvision ? "有" : "没有")")
        lines.append("运行模式：\(mode.title)")
        lines.append("")
        lines.append("【优先级规则逐条命中】")
        for (i, rule) in rules.enumerated() {
            lines.append("\(i + 1). \(rule)")
        }
        lines.append("")
        lines.append("【按这台设备算出的最终顺序】")
        for (i, channel) in order.enumerated() {
            var extra = ""
            if channel.needsLoopback && (edition == .free || !hasTunnelExtension) {
                extra = "  ← 本包无隧道扩展，会真实尝试并记「不可用」"
            }
            lines.append(String(format: "%d. %@  [%@]", i + 1, channel.title, channel.rawValue))
            lines.append("   原语：\(channel.primitive)")
            lines.append("   依赖：\(channel.dependency)\(extra)")
        }
        lines.append("")
        lines.append("【两种运行模式】")
        lines.append("· 兼容模式（默认）：按上面顺序依次尝试，某条通道导入失败就自动切下一条；任意一条回读确认成功即停止，后面的通道不再跑。")
        lines.append("· 完整模式：依次走完全部 \(order.count) 条，不因成功或失败中断；全部执行完毕后统一触发一次重启（转菊花），不会每条通道各重启一次。")
        lines.append("")
        lines.append("【两个版本】")
        lines.append("· 普通版 Vellum-fix62-free.ipa：删掉 PlugIns，普通 ID 签 / 自签 / 免费证书可直接安装；本机漏洞通道全部可用，回环通道会明确记为不可用。")
        lines.append("· 付费版 Vellum-fix62-paid.ipa：保留完整插件，付费证书安装；全部 \(order.count) 条通道都可用。")
        lines.append("")
        lines.append("【实测口径】")
        lines.append("· 通道自检（dry-run）会对每条通道真实发起取权探测，不写任何壁纸文件；结果写入 vellum-diag.log，前缀 channel-probe。")
        lines.append("· 兼容模式的自动回退与完整模式的统一重启，都以日志里的 channel-attempt / respring-unified 为准。")
        lines.append("· 真机侧需要侧载后点一次「应用」；本报告的 dry-run 结果只代表取权层，不代表壁纸一定被 PosterBoard 收录。")
        if let probe = probe, !probe.isEmpty {
            lines.append("")
            lines.append("【本次通道自检结果】")
            for (i, item) in probe.enumerated() {
                lines.append("\(i + 1). \(item.channel.title)：\(item.ok ? "可用" : "不可用") — \(item.detail)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 调度器

enum WallpaperChannelRouter {
    private static let lock = NSLock()
    private static var _active: WallpaperChannel?

    static var active: WallpaperChannel? {
        lock.lock()
        defer { lock.unlock() }
        return _active
    }

    /// 切换当前通道。传 nil 恢复默认行为（与 fix61 完全一致）。
    /// ⚠️ 换通道前必须结束上一份租约，否则 app group 的 Caches 会一直
    /// 指着别人的容器，后面所有取权都变 -2 / -7（fix56/fix57 的教训）。
    static func activate(_ channel: WallpaperChannel?) {
        DirectWallpaperStore.endLease()
        DirectWallpaperStore.resetChannelCache()
        // ★ build282：换通道后容器扫描能力变了（hotd0g 下能直接列目录），
        //   上一轮按旧能力扫出来的结果必须作废，否则会一直复用空结果。
        PosterBoardContainer.invalidateCache()
        lock.lock()
        _active = channel
        lock.unlock()

        if let channel = channel {
            // 26.x 的旧 AppGroup 路径要用 altFlags；27.x 用主值。
            // 这里传的是路径提示，不是真实容器路径（activate 拿不到容器）。
            let hint = "/private/var/mobile/Containers/Shared/AppGroup"
            let flags = hint.withCString { MCM27RecommendedFlags($0) }
            MCM27SetFlagPreference(flags)
            // 回读一次：确认 C 侧真的记住了，而不是「设了但没生效」。
            let applied = MCM27FlagPreference()
            DiagLog.append("channel: activate \(channel.rawValue) flags=0x"
                           + "\(String(flags, radix: 16)) applied=0x\(String(applied, radix: 16))")
        } else {
            MCM27SetFlagPreference(0)
            DiagLog.append("channel: deactivate (default behavior)")
        }
    }

    /// 真实调用 TerminalSBX 附带的 C 能力，返回人话结果（只探测，不改文件）。
    /// 这几项是「新漏洞有没有带来额外可用能力」的设备端证据。
    static func capabilityProbe(_ channel: WallpaperChannel) -> String {
        switch channel {
        case .containerEnumeration:
            var out: UnsafeMutablePointer<CChar>?
            let rc = MCM27EnumerateClass(2, &out)
            guard rc == 0, let buffer = out else {
                return "容器类枚举不可用（rc=\(rc)，这台系统可能没有 iterate 接口）"
            }
            defer { free(buffer) }
            let rows = String(cString: buffer)
                .split(separator: "\n", omittingEmptySubsequences: true)
            // 顺带真实跑一遍「完整挂载根表」和「getxattr 读 bundle id」，
            // 这两项也要在真机自检里留证据，不能只躺在源码里。
            let roots = String(cString: MCM27ContainerRoots())
                .split(separator: "\n", omittingEmptySubsequences: true)
            var bundleNote = ""
            if let first = rows.first {
                let path = first.split(separator: "\t").first.map(String.init) ?? ""
                let bid = path.withCString { String(cString: MCM27BundleID($0)) }
                bundleNote = bid.isEmpty ? "" : "；首个容器 bundleID=\(bid)"
            }
            DiagLog.append("capability: enumerate class2 -> \(rows.count) containers, roots -> \(roots.count)")
            return "containermanagerd iterate 列出 \(rows.count) 个 Application 容器"
                + "（挂载根 \(roots.count) 个\(bundleNote)，新能力可用）"

        case .pathleakInode:
            let root = "/private/var/mobile/Containers/Data/Application"
            var out: UnsafeMutablePointer<CChar>?
            let rc = root.withCString { MCM27ListChildren($0, 200_000, &out) }
            guard rc == 0, let buffer = out else {
                return "inode 枚举不可用（rc=\(rc)）"
            }
            defer { free(buffer) }
            let rows = String(cString: buffer)
                .split(separator: "\n", omittingEmptySubsequences: true)
            DiagLog.append("capability: pathleak -> \(rows.count) children")
            return "fsgetpath 枚举到 \(rows.count) 个容器直接子项（现有能力可用）"

        case .worseQueryFree, .paidMCM27, .class2Fallback:
            var out: UnsafeMutablePointer<CChar>?
            let rc = MCM27GroupCandidates(&out)
            guard rc == 0, let buffer = out else {
                return "app group 候选解析失败（rc=\(rc)）"
            }
            defer { free(buffer) }
            let rows = String(cString: buffer)
                .split(separator: "\n", omittingEmptySubsequences: true)
            DiagLog.append("capability: group candidates -> \(rows.count)")
            return "解析到 \(rows.count) 个 app group 候选（Info.plist / entitlements / embedded.mobileprovision）"

        default:
            return ""
        }
    }

    /// 对每条通道真实跑一次取权探测，不写任何壁纸文件。
    /// 这是「全部通道都要实测」里能在设备端自动完成的部分。
    static func dryRun(containerPath: String) -> [ChannelProbeOutcome] {
        let (order, _) = DeviceChannelProfile.current().orderedChannels()
        var outcomes: [ChannelProbeOutcome] = []
        for channel in order {
            activate(channel)
            if channel.needsLoopback {
                let available = TunnelManager.isTunnelExtensionAvailable
                let detail = available
                    ? "隧道扩展存在，本步只探测扩展，不连回环设备。"
                    : "本包没有 Network Extension 插件，回环通道不可用（普通签名版常见）。"
                let cap = capabilityProbe(channel)
                let full = cap.isEmpty ? detail : detail + "；" + cap
                outcomes.append(ChannelProbeOutcome(channel: channel, ok: available, detail: full))
                DiagLog.append("channel-probe: \(channel.rawValue) ok=\(available) \(full)")
                continue
            }
            let report = DirectWallpaperStore.diagnose(containerPath: containerPath)
            let ok = report.direct
            let cap = capabilityProbe(channel)
            let base = ok ? report.headline : "\(report.headline) · \(report.detail)"
            let detail = cap.isEmpty ? base : base + "；" + cap
            outcomes.append(ChannelProbeOutcome(channel: channel, ok: ok, detail: detail))
            DiagLog.append("channel-probe: \(channel.rawValue) ok=\(ok) \(detail)")
            DirectWallpaperStore.endLease()
        }
        activate(nil)
        return outcomes
    }
}

// MARK: - build254 · hotd0g 沙盒逃逸

/// hotd0g（lostfnm，GPL-3.0）的 Swift 收口。
///
/// 原理（上游 README，逐条对过源码）：
///   · `siriactionsd` 的 `-[VCVoiceShortcutManagerAccessWrapper resolveBookmarkData:completion:]`
///     漏了 `VCAccessSpecifier -allowFileBookmarksAccess` 校验 —— 任何 App 都能让它
///     解析一份自己造的 bookmark，并拿回一个带 sandbox extension 的
///     `FPSandboxingURLWrapper`；
///   · 解析路径上**不校验** bookmark 里的 FileProvider blob，于是把 provider 换成
///     `PhotosFileProvider`、item 写成 `../../../../Data/Application/…` 就能穿到别人
///     的容器；换成 `LocalStorage` 的 `fid=<inode>` 则能覆盖 `/private/var/mobile/Library`；
///   · 拿回来的 extension 直接 `sandbox_extension_consume()`，本进程立刻可读写。
///
/// 和旧原语（class-7 租约 / class-13 穿越 / 回环隧道 / 内核链）的关键区别：
/// **不需要任何 entitlement**。它只用普通 App 就能做的两件事，所以：
///   · 不需要企业证书，Apple ID 自签可用；
///   · 不需要 app group、不需要 Network Extension、不需要配对文件。
enum Hotd0g {
    struct Grant {
        let ok: Bool
        let stage: String
        let detail: String
        /// XPC 链路本身是否还活着（不代表权限拿到了，只代表连接在）。
        var alive: Bool = true
        /// connect 阶段的状态标签：alive / probe-silent / reused / invalidated / interrupted
        var state: String = ""
        /// build256：从系统 LaunchDaemons 里扫出来的快捷指令相关 daemon（诊断用）
        var catalog: String = ""
    }

    private static let lock = NSLock()
    private static var connected: Grant?
    private static var grantedRoots: [String] = []
    private static var loggerInstalled = false

    // ★ build289：弱签名限时探测的进程内缓存。
    //   读不到 siri / MCM 不代表 daemon 一定拒 —— 这里真连一次，结论只算一次，
    //   避免「每点一次都等 8 秒」的老毛病。
    private static var weakProbe: Grant?
    private static var weakProbeTried = false

    private static func weakSignatureProbe() -> Grant {
        lock.lock()
        if weakProbeTried, let cached = weakProbe {
            lock.unlock()
            return cached
        }
        lock.unlock()

        hd_set_resolve_timeout(2.5)
        let probe = connectIfNeeded()
        hd_set_resolve_timeout(8)

        lock.lock()
        weakProbe = probe
        weakProbeTried = true
        lock.unlock()
        DiagLog.append("hotd0g: 弱签名限时探测 \(probe.ok ? "通了" : "失败")"
                       + "（state=\(probe.state)）— \(probe.detail)")
        return probe
    }

    /// 所有 App 容器都在 `Containers/Data` 下面；PhotosFileProvider 的穿越
    /// 入口只对 **Containers/Media 的子路径**成立，所以签这里的 `Data` 而不是根。
    static let containersDataRoot = "/private/var/mobile/Containers/Data"
    static let mediaRoot = "/private/var/mobile/Media"
    static let libraryRoot = "/private/var/mobile/Library"

    private enum Region {
        case containers
        case media
        case library
        case other
    }

    // MARK: 环境

    static var osText: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// 上游声明支持 iOS 15.0 – 27.3（RC）。超出范围只记日志，不硬拦 ——
    /// 说不定系统只是换了小版本号，真机自检才是最准的证据。
    static var isSupportedOS: Bool {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        if v.majorVersion < 15 { return false }
        if v.majorVersion > 27 { return false }
        if v.majorVersion == 27 { return v.minorVersion <= 3 }
        return true
    }

    /// `/var/…` → `/private/var/…`。上游按 `/private` 拼穿越层级，别名会让层级算错。
    static func normalize(_ path: String) -> String {
        if path.hasPrefix("/private/") { return path }
        if path.hasPrefix("/var/") || path.hasPrefix("/etc/") || path.hasPrefix("/tmp") {
            return "/private" + path
        }
        return path
    }

    private static func installLogger() {
        lock.lock()
        let done = loggerInstalled
        loggerInstalled = true
        lock.unlock()
        guard !done else { return }
        hd_set_logger { line in
            DiagLog.append("hotd0g> \(line)")
        }
    }

    // MARK: 连接

    /// 连 siriactionsd。
    ///
    /// build255：连接被系统断开（interruption / invalidation）时会自动重建并重试，
    /// 最多 3 轮；`force: true` 会先丢掉旧连接，用于界面上的人工实测。
    static func connectIfNeeded(force: Bool = false) -> Grant {
        if force { reset() }
        lock.lock()
        if let cached = connected {
            lock.unlock()
            return cached
        }
        lock.unlock()

        installLogger()
        var last: Grant?
        for attempt in 1...3 {
            let g = connectOnce()
            last = g
            if g.ok {
                lock.lock()
                connected = g
                lock.unlock()
                // build257：连上了就把「连不上」的记录清掉，不然 R10b 会一直生效。
                WallpaperChannelPreference.clearHotd0gConnectFailed()
                return g
            }
            DiagLog.append("hotd0g: connect 第 \(attempt) 次失败（state=\(g.state)）— \(g.detail)")
            // 探针沉默但链路活着，不需要重连，直接交出去让 resolve 去证。
            if g.alive { break }
            if attempt < 3 {
                reset()
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
        let g = last ?? Grant(ok: false, stage: "connect", detail: "连不上 siriactionsd", alive: false)
        lock.lock()
        connected = g
        lock.unlock()
        DiagLog.append("hotd0g: connect FAIL \(g.detail)")
        // build257：这一行以前漏了 —— 只定义了标记却没人写，R10b 的兜底永远不触发，
        // 结果就是「hotd0g 连不上 → 只跑 hotd0g → 一张都导不进去」。
        WallpaperChannelPreference.markHotd0gConnectFailed()
        return g
    }

    /// 丢掉当前连接与已拿到的扩展记录（扩展本身由系统在进程内维持，这里只是不再复用）。
    static func reset() {
        hd_reset_connection()
        lock.lock()
        connected = nil
        grantedRoots.removeAll()
        // build289：人工重连（自检 / 实测）允许重新做一次弱签名探测。
        weakProbe = nil
        weakProbeTried = false
        lock.unlock()
        DiagLog.append("hotd0g: connection reset")
    }

    /// 当前链路状态，不改动连接。
    static func connectionState() -> String {
        guard let raw = hd_connection_state() else { return "unknown" }
        let alive = num(raw["alive"]) == 1 ? "alive" : str(raw["state"])
        let err = str(raw["proxyError"])
        return err.isEmpty ? alive : "\(alive)，最后一条 XPC 错误：\(err)"
    }

    /// build260：这条连接现在是不是活的（不改动连接，只是读状态）。
    /// 系统调整要在主线程决定「能不能用 hotd0g」，有活跃连接才敢用 —— 否则
    /// 一次 connect 就要等 1.2 秒静置，界面会明显卡住。
    static var hasLiveConnection: Bool {
        guard let raw = hd_connection_state() else { return false }
        return num(raw["alive"]) == 1
    }

    // MARK: build267 · MobileHouseArrest（ContainerManager）后端

    /// 本进程签名身份是不是 `com.apple.mobile.MobileHouseArrest`，且框架能加载。
    /// 这条与 XPC 无关，主线程直接问不会卡。
    ///
    /// 为什么要有它：hotd0g 在 siriactionsd 的 `allowConnection` 上就被拒，
    /// 真机取证（build264–266）坐实原因是签名缺 `com.apple.developer.siri`。
    /// ContainerManager 不看 entitlement，只认签名身份 —— 改 bundle id 即可。
    static var mcmReady: Bool { hd_mcm_ready() }

    /// ★ build271：本进程真的拿到 `com.apple.developer.siri` 了吗。
    /// 这一条在，hotd0g 才是能跑的那条路（它覆盖 /private/var 整片，
    /// 比 MCM 只管容器宽得多），此时就不能让 MCM 抢在前面。
    static var siriEntitled: Bool { hd_siri_entitled() }

    // MARK: - build282 · 签名体检

    struct SigningInfo {
        var appID = ""
        var appIDBundle = ""
        var bundleID = ""
        var team = ""
        var siri = false
        var mcm = false
        /// App ID 去掉 TeamID 前缀后，与 App 自己的 Bundle ID 一字不差。
        var match = false
        /// 签名用的是 `TEAMID.*` 这种通配符 App ID。
        var wildcard = false
        var certKind = ""
        var getTaskAllow = ""
        var betaReports = ""
        var verdict = ""

        /// hotd0g 在这份签名下**有没有可能**跑起来。
        ///
        /// 三条都要：显式 App ID（SiriKit 不认通配符）、App ID 与包名一致
        /// （siriactionsd 按 identity 校验）、带 siri 或 MCM 身份（否则门口就被拒）。
        /// 任何一条不满足，后面整条链就是「必然超时」，不该再花几十秒去试。
        var hotd0gViable: Bool {
            !appID.isEmpty && !wildcard && match && (siri || mcm)
        }

        /// 两行摆到界面上（自检 / 诊断文本共用）。
        var lines: [String] {
            var out: [String] = []
            out.append("签名：App ID \(appID.isEmpty ? "(读不到)" : appID)")
            out.append("      包名 \(bundleID.isEmpty ? "(未知)" : bundleID)"
                       + " · Team \(team.isEmpty ? "(未知)" : team)"
                       + " · siri=\(siri ? 1 : 0) · MCM=\(mcm ? 1 : 0)"
                       + (certKind.isEmpty ? "" : " · \(certKind)"))
            out.append("      结论：\(verdict)")
            return out
        }
    }

    static func signingInfo() -> SigningInfo {
        guard let raw = hd_signing_summary() else {
            return SigningInfo(verdict: "签名体检接口没有返回（底层 dlsym 失败）")
        }
        var info = SigningInfo()
        info.appID = str(raw["appID"])
        info.appIDBundle = str(raw["appIDBundle"])
        info.bundleID = str(raw["bundleID"])
        info.team = str(raw["team"])
        info.siri = num(raw["siri"]) == 1
        info.mcm = num(raw["mcm"]) == 1
        info.match = num(raw["match"]) == 1
        info.wildcard = num(raw["wildcard"]) == 1
        info.certKind = str(raw["certKind"])
        info.getTaskAllow = str(raw["getTaskAllow"])
        info.betaReports = str(raw["betaReports"])
        info.verdict = str(raw["verdict"])
        return info
    }

    /// ★ build282：进程内 hotd0g **真的**就位了吗（不只是调度器标记）。
    ///
    /// 为什么需要它：`active` 只在导入调度器 `activate()` 之后才有值。
    /// 自检页、冷启动、第一次导入之前，`active` 恒为 nil —— 于是
    /// `DirectWallpaperStore.grantAccess` 走旧租约机器、容器扫描用
    /// 「400 个候选 / 无期限」的慢预算。iPhone 15 上因为先导入过所以秒过，
    /// 从没导入过的机器就表现为「通道一直检测」。
    static var hotd0gReady: Bool {
        if WallpaperChannelRouter.active == .hotd0g { return true }
        guard siriEntitled else { return false }
        lock.lock()
        let cached = connected
        lock.unlock()
        return cached?.ok ?? false
    }

    // MARK: - build279 · 用户载体（blobswap 的硬性前提）

    private static let carrierKey = "vellum.hotd0g.carrier_bookmark"
    private static let carrierPathKey = "vellum.hotd0g.carrier_path"

    /// 当前载体文件夹路径（只用于界面显示）。
    static var carrierPath: String {
        UserDefaults.standard.string(forKey: carrierPathKey) ?? ""
    }

    static var hasCarrier: Bool {
        guard let bm = UserDefaults.standard.data(forKey: carrierKey) else { return false }
        return !bm.isEmpty
    }

    /// ★ build291：载体记录还在，不代表那个文件夹还在。
    ///
    /// 手动选的载体是「文件」里的某个文件夹，用户清理空间时很容易被删掉。
    /// 载体一旦不存在，`fp:` 的相对基准就落在空处：daemon 依旧回 token、
    /// 自检依旧绿灯，真正建 / 拷文件时才报没有写入权限。
    /// 路径为空（自动载体没记路径）时返回 true —— 交给 `autoCarrierIfNeeded` 决定。
    static func carrierStillExists() -> Bool {
        let path = carrierPath
        guard !path.isEmpty else { return true }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// 存用户选的文件夹，并立刻交给 C 层。
    ///
    /// 为什么一定要用户选：blobswap 的 `AppState` 在没有载体时直接拒绝出 token
    /// （`request_carrier_setup = true`），弹窗让用户从「我的 iPhone」选一个文件夹。
    /// 载体不是加速手段，它是伪造 `fp:` item 的**相对基准**：
    /// 用户选的文件夹在 LocalStorage 的用户域里，`../../../../../Media` 这类
    /// 穿越串才落在真实存在的路径上。拿 App 自己的容器或 CloudDocs 当载体，
    /// domain 不同、层数不同，穿越全都会落到不存在的路径 —— 表现就是
    /// 「连接成功、自检绿灯、导入一张都进不去」。
    @discardableResult
    static func setCarrierFolder(_ url: URL) -> Bool {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let bm = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil,
                                          relativeTo: nil)
            guard !bm.isEmpty else { return false }
            UserDefaults.standard.set(bm, forKey: carrierKey)
            UserDefaults.standard.set(url.path, forKey: carrierPathKey)
            hd_set_carrier(bm)
            // 换载体 → 旧连接上已经算出来的东西全部作废，重连一次更干净。
            reset()
            DiagLog.append("hotd0g: 用户载体已设为 \(url.path)（\(bm.count) B）")
            return true
        } catch {
            DiagLog.append("hotd0g: 载体 bookmark 失败 \(error.localizedDescription)")
            return false
        }
    }

    static func clearCarrierFolder() {
        UserDefaults.standard.removeObject(forKey: carrierKey)
        UserDefaults.standard.removeObject(forKey: carrierPathKey)
        hd_set_carrier(nil)
        DiagLog.append("hotd0g: 用户载体已清除")
    }

    /// 启动时把上次的载体交回 C 层（否则每次冷启动都退回去猜载体）。
    static func restoreCarrierFolder() {
        guard let bm = UserDefaults.standard.data(forKey: carrierKey), !bm.isEmpty else { return }
        hd_set_carrier(bm)
        DiagLog.append("hotd0g: 已恢复载体 \(carrierPath)（\(bm.count) B）")
    }

    // MARK: - build281 · 自动载体（用户零操作）

    /// 没有载体时自动建一个：直接拿 App 自己的 `Documents`
    /// （=「文件 › 我的 iPhone › Vellum」）当载体。
    ///
    /// 老板 2026-12-13：「安装之后需要选载体」这一步太麻烦，能不能自动。
    /// 能 —— 因为这个目录的深度和上游穿越串严格对齐（见 `hd_auto_carrier` 注释），
    /// 和用户手动从「我的 iPhone」选它是同一个结果，不需要弹任何窗。
    ///
    /// 全部离线判定（bookmark 里的 fp: 记录是本地解析），所以放在主线程也不卡。
    @discardableResult
    static func autoCarrierIfNeeded() -> Bool {
        if hasCarrier { return true }
        installLogger()
        let docs = (NSHomeDirectory() as NSString).appendingPathComponent("Documents")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: docs, isDirectory: &isDir), isDir.boolValue else {
            DiagLog.append("hotd0g: 自动载体失败 —— 没有 Documents 目录")
            return false
        }
        guard let raw = hd_auto_carrier(docs) else { return false }
        guard num(raw["ok"]) == 1, let bm = raw["bm"] as? Data, !bm.isEmpty else {
            DiagLog.append("hotd0g: 自动载体失败 —— \(str(raw["detail"]))")
            return false
        }
        UserDefaults.standard.set(bm, forKey: carrierKey)
        UserDefaults.standard.set(docs, forKey: carrierPathKey)
        hd_set_carrier(bm)
        // 换载体 → 旧连接上算出来的穿越结果全部作废，重连一次更干净。
        reset()
        DiagLog.append("hotd0g: 自动载体 = \(docs)（\(bm.count) B，用户零操作）")
        return true
    }

    /// 当前载体解析状态（界面 / 诊断用）。
    static func carrierCheck() -> (ok: Bool, detail: String) {
        installLogger()
        guard let raw = hd_carrier_check() else { return (false, "没有返回") }
        return (num(raw["ok"]) == 1, str(raw["detail"]))
    }

    /// MCM 后端一行状态，给界面和诊断用。
    static var mcmReport: String { hd_mcm_report() ?? "" }

    /// 直接用 MCM 为 `path` 签一份容器租约。成功返回拿到的容器根路径。
    /// 失败返回 nil —— 调用方再走 hotd0g 的老路。
    static func mcmGrant(_ path: String) -> (ok: Bool, detail: String, root: String) {
        guard hd_mcm_ready() else { return (false, "MCM 未就位", "") }
        guard let raw = hd_grant(path) else { return (false, "没有返回", "") }
        let backend = str(raw["backend"])
        guard backend == "mcm", num(raw["ok"]) == 1 else {
            return (false, str(raw["detail"]).isEmpty ? "MCM 租约失败" : str(raw["detail"]), "")
        }
        return (true, str(raw["detail"]), str(raw["resolvedPath"]))
    }

    // MARK: build257 · 连接层自检

    /// 单个名字的 launchd 检查（认得 / 沙盒拒 / 没这个名字）。
    static func bootstrapCheck(_ name: String) -> String {
        installLogger()
        return hd_bootstrap_check(name) ?? "未知"
    }

    /// 界面用的一行摘要：每个候选名 launchd 认不认。
    static func bootstrapSummary() -> String {
        let names = ["com.apple.siri.VoiceShortcuts.xpc",
                     "com.apple.siriactionsd.xpc",
                     "com.apple.siri.actionprediction.xpc"]
        return names.map { "\($0) → \(bootstrapCheck($0))" }.joined(separator: "；")
    }

    /// 完整自检报告（多行），落进诊断日志。
    static func diagnoseReport() -> String {
        installLogger()
        return hd_diagnose() ?? ""
    }

    /// build259：隔离探针 —— 单独一条一次性连接问 getVoiceShortcuts。
    ///
    /// build255–258 把它当成「daemon 在不在」的控制探针，排在 grant 前面；
    /// 真机日志的顺序（alive → INTERRUPTED → 4097）说明**是它把整条连接连坐弄死的**。
    /// 这里让它在一次性连接上单跑，坏也污染不到主连接，同时把结论说出来。
    static func isolatedProbe() -> String {
        installLogger()
        guard let raw = hd_probe_voice_shortcuts() else { return "没有返回" }
        let verdict = str(raw["verdict"])
        if !verdict.isEmpty { return verdict }
        return str(raw["error"])
    }

    private static let selfTestKey = "vellum.hotd0g.selftest.build"
    private static let probeFileName = "hotd0g-probe.log"

    /// 诊断报告单独存一个文件。
    ///
    /// 主日志是按长度裁旧行的：build257 的自检结果就是**还没被读走就被裁掉了**，
    /// 所以现场必须落到一个不会被裁的地方。
    static func writeProbeReport(_ text: String) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(probeFileName)
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        let stamp = ISO8601DateFormatter().string(from: Date())
        let block = "\n===== \(stamp) · build \(build) =====\n" + text + "\n"
        guard let data = block.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            if size > 512 * 1024 { try? handle.truncate(atOffset: 0) }
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    /// 启动即跑。
    ///
    /// · 每个新版本第一次启动：跑完整自检（含真连一次）。
    /// · `VELLUM_HOTD0G_PROBE=1`：强制跑完整自检 —— 诊断时远程带环境变量启动就能触发。
    /// · `VELLUM_HOTD0G_SERVICE=<名字>`：只试这个名字，换名字逐个验证不用重新出包。
    static func launchChecks() {
        // ★ build279：先把上次选的载体交回 C 层。
        //   漏了这一步，冷启动后 `FPCarrier` 只能去猜 CloudDocs / home，
        //   真机日志里那条 `NSCocoaErrorDomain 260` 就是这么来的。
        restoreCarrierFolder()
        // ★ build281：没有载体就当场自动建一个（Documents，纯本地判定，毫秒级）。
        //   这样装机后第一次导入不用再钻进「更多设置 › 壁纸通道」手选。
        if !hasCarrier {
            _ = autoCarrierIfNeeded()
        }
        let env = ProcessInfo.processInfo.environment
        if let name = env["VELLUM_HOTD0G_SERVICE"], !name.isEmpty {
            hd_set_service_override(name)
            DiagLog.append("hotd0g: 本次只试指定服务名 \(name)")
        }
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "0"
        let firstRun = UserDefaults.standard.string(forKey: selfTestKey) != build
        let forced = env["VELLUM_HOTD0G_PROBE"] == "1"
        if firstRun { UserDefaults.standard.set(build, forKey: selfTestKey) }
        let full = firstRun || forced

        DispatchQueue.global(qos: .utility).async {
            let report = full ? diagnoseReport() : (hd_names_report() ?? "")
            writeProbeReport(report)
            DiagLog.append("hotd0g: 自检已写 \(probeFileName)（\(full ? "完整" : "快速")）")
            if full, report.contains("结论：CONNECT_OK") {
                WallpaperChannelPreference.clearHotd0gConnectFailed()
            }
            // build260：预热连接。
            // 系统调整写 plist 时要在主线程判断「能不能用 hotd0g」，
            // 只有这里已经连上，那边才敢直接用（否则一次 connect 要静置 1.2 秒）。
            if !full {
                let conn = connectIfNeeded()
                DiagLog.append("hotd0g: 预热连接 ok=\(conn.ok)（\(conn.state)）— \(conn.detail)")
            }
        }
    }

    private static func connectOnce() -> Grant {
        guard let raw = hd_connect() else {
            return Grant(ok: false, stage: "connect", detail: "hd_connect 没有返回", alive: false)
        }
        let ok = num(raw["ok"]) == 1
        let alive = raw["alive"] == nil ? ok : num(raw["alive"]) == 1
        let state = str(raw["state"])
        let control = str(raw["control"])
        let real = num(raw["protocolReal"]) == 1 ? "真协议" : "本地声明"
        let service = str(raw["service"])
        let catalog = str(raw["catalog"])

        if ok {
            var detail: String
            if control == "quiet-idle" {
                detail = "已连上 siriactionsd（\(service.isEmpty ? "真名未知" : service)，\(real)）；"
                    + "静置 1.2 秒链路仍活着（这一版不再用 getVoiceShortcuts 当门槛——"
                    + "那个调用会把整条连接连坐弄死）"
            } else if num(raw["probeTimedOut"]) == 1 || control == "probe-silent" {
                detail = "已连上 siriactionsd（\(service.isEmpty ? "真名未知" : service)，\(real)）；"
                    + "控制探针 2.5 秒没回复，但链路没断 —— 权限校验走的是另一条漏审的方法，继续实测"
            } else {
                detail = "已连上 siriactionsd（\(service.isEmpty ? "真名未知" : service)，\(control)，\(real)）"
            }
            return Grant(ok: true, stage: "connect", detail: detail,
                         alive: true, state: state, catalog: catalog)
        }

        var why = str(raw["error"])
        if why.isEmpty { why = control }
        if why.isEmpty { why = "连不上 siriactionsd" }
        return Grant(ok: false, stage: "connect", detail: why,
                     alive: alive, state: state, catalog: catalog)
    }

    // MARK: 取权

    /// 拿到 `path` 的读写权限。已经是可访问状态就不重复签（每次签都是一次
    /// XPC 往返，导入 20 张壁纸会白跑 20 次）。
    /// `skipConnectGate` 只给诊断用：连接被判死时也把三条路走一遍，让真实错误码露出来。
    /// `timeout` 只在主线程路径上用（系统调整写 plist），避免 daemon 不回时把界面卡死。
    static func grant(_ rawPath: String, skipConnectGate: Bool = false,
                      timeout: Double = 8) -> Grant {
        if timeout != 8 { hd_set_resolve_timeout(timeout) }
        defer { if timeout != 8 { hd_set_resolve_timeout(8) } }
        let path = normalize(rawPath)
        guard !path.isEmpty else {
            return Grant(ok: false, stage: "input", detail: "路径为空")
        }
        if isCovered(path) {
            return Grant(ok: true, stage: "reuse",
                         detail: "已在已拿到的扩展范围内（\(coveringRoot(path) ?? path)）")
        }

        // ★ build267：MobileHouseArrest 直通 —— 排在最前面，也不等 XPC 连接。
        //   hotd0g 在 daemon 门口就被拒（缺 siri 授权），以前每条路径都要把
        //   photos / fid / bookmark 三条全撞一遍超时，界面上就是一直打圈。
        //   MCM 签名身份就位时一次容器查询就能签出租约，毫秒级返回。
        if hd_mcm_ready() && !siriEntitled {
            let m = mcmGrant(path)
            DiagLog.append("mcm: grant \(m.ok ? "OK" : "FAIL") \(path) — \(m.detail)")
            if m.ok {
                remember(path)
                return Grant(ok: true, stage: "mcm", detail: m.detail)
            }
            // ★ build271：MHA 身份下 hotd0g 一定被拒（缺 siri 授权），
            //   再往下走就是 8 秒一次的 no reply —— 界面表现就是一直打圈。
            //   失败就当场交回真实原因，别再连坐。
            return Grant(ok: false, stage: "mcm", detail: m.detail)
        }

        if !skipConnectGate {
            let conn = connectIfNeeded()
            guard conn.ok else {
                return Grant(ok: false, stage: "connect", detail: conn.detail, alive: conn.alive, state: conn.state)
            }
        }

        var attempts: [(String, () -> Grant)] = []
        switch region(of: path) {
        case .containers, .media:
            attempts.append(("photos", { fromPhotos(path) }))
            // 诊断模式跳过 fid：那条路要先全盘扫 inode（BuildInoMap），太慢。
            if !skipConnectGate { attempts.append(("fid", { fromFid(path) })) }
            attempts.append(("bookmark", { fromBookmark(path) }))
        case .library:
            attempts.append(("fid", { fromFid(path) }))
            attempts.append(("photos", { fromPhotos(path) }))
            attempts.append(("bookmark", { fromBookmark(path) }))
        case .other:
            // ★ build261：/private/var 下其它位置（系统调整要用的）也先试穿越，
            //   再退回普通书签。
            if path.hasPrefix("/private/var/") {
                attempts.append(("traverse", { fromPhotos(path) }))
            }
            attempts.append(("bookmark", { fromBookmark(path) }))
        }

        var reasons: [String] = []
        for (name, run) in attempts {
            let result = run()
            DiagLog.append("hotd0g: \(name) \(result.ok ? "OK" : "FAIL") \(path) — \(result.detail)")
            if result.ok {
                remember(path)
                return Grant(ok: true, stage: name, detail: result.detail)
            }
            reasons.append("\(name)：\(result.detail)")
        }
        return Grant(ok: false, stage: "all-failed", detail: reasons.joined(separator: "；"))
    }

    /// 壁纸导入开始前的预热：连上 + 拿到所有 App 容器所在的 `Containers/Data`。
    /// 成功之后容器定位可以直接列目录，写入也不必每条通道各签一次。
    static func prepareForWallpaper() -> (ok: Bool, detail: String, log: [String]) {
        var lines: [String] = []

        // ★ build284：签名在门口就不成立时，直接判失败，不去连 siriactionsd。
        //
        // 以前这一步不看签名：`siri=0` 也照样 `connectIfNeeded()`，而
        // `-shouldAcceptNewConnection:` 会静默丢弃 → 客户端等 8 秒超时。
        // 自检 / 导入各来一次，就是用户看到的「一直在检测」。
        // 通配符 App ID、App ID 与包名不一致，同样必然被拒，一并短路。
        //
        // ★ build289：**不再「读不到 entitlement 就判死」**。
        //
        //   284 的短路依据是 `SecTaskCopyValueForEntitlement` 的返回值。但那只
        //   说明「能读到什么」，不等于「daemon 会拒」。实际见过两种反例：
        //   ① 重签 / TrollStore 形态下 entitlement 读不到，连接却照样被接受；
        //   ② iOS 27 换了 entitlement / 服务名。
        //   一旦误判，明明能用的机器会被自己的前置判定挡在门外 —— 表现就是
        //   「同一份 IPA，别人能用我不能用」。
        //   所以改成：读不到资格时**限时试一次真连接**（2.5s/次，结论按进程缓存），
        //   连上了就继续走，连不上再报「签名不合格」并附上真实错误。
        let sign = signingInfo()
        let hasMcmIdentity = hd_mcm_ready()
        if !sign.siri && !hasMcmIdentity {
            let probe = weakSignatureProbe()
            guard probe.ok else {
                lines.append("签名：\(sign.verdict)")
                lines.append("限时探测：connect 失败（\(probe.state)）— \(probe.detail)")
                return (false,
                        "签名不具备 hotd0g 准入 —— \(sign.verdict)"
                        + "（限时探测也失败：\(probe.detail)）",
                        lines)
            }
            lines.append("签名：\(sign.verdict)")
            lines.append("限时探测：读不到 siri/MCM，但 siriactionsd 接受了连接"
                         + "（\(probe.state)）→ 继续尝试，不前置判死")
        }
        if sign.siri && !sign.wildcard && !sign.match {
            lines.append("签名：\(sign.verdict)")
            return (false,
                    "签名身份与包名不一致，siriactionsd 会断连 —— \(sign.verdict)",
                    lines)
        }

        // ★ build289：预热前先把载体补齐（全新安装第一次导入时这一步没人做过）。
        //   载体的作用见 build279 注释：它是伪造 `fp:` item 的相对基准，
        //   缺了它 photos 穿越全落在不存在的路径上，取权必然失败。
        if !hasCarrier {
            let auto = autoCarrierIfNeeded()
            lines.append("载体：\(auto ? "自动建立 \(carrierPath)" : "自动建立失败（需要手动选一个文件夹）")")
        } else if !carrierStillExists() {
            // ★ build291：载体**记录**还在，但那个文件夹已经被删掉 / 挪走。
            //   这时穿越用的相对基准落在不存在的路径上 —— daemon 照样回 token、
            //   自检照样绿灯，真正写文件时才 513。第一次导入成功、之后文件夹被
            //   清理过的机器，第二次导入就是死在这一步。
            let stale = carrierPath
            clearCarrierFolder()
            let auto = autoCarrierIfNeeded()
            lines.append("载体：原记录 \(stale) 已不存在，"
                         + (auto ? "已重建自动载体 \(carrierPath)" : "重建失败（请手动选一个文件夹）"))
            DiagLog.append("hotd0g: 载体失效重建 stale=\(stale) auto=\(auto)")
        } else {
            lines.append("载体：\(carrierPath)")
        }

        // ★ build267：MobileHouseArrest 就位时完全不碰 siriactionsd ——
        //  容器目录一次查询就签下来了，不用等 XPC 静置，也不会因为
        //  allowConnection 被拒而把整轮导入拖成"一直打圈"。
        //
        // ★ build278：两处对齐 `grant()` 的判据 ——
        //  ① 有 siri 时不让 MCM 抢在前面（hotd0g 覆盖面更大，MCM 只管自家容器）；
        //  ② **成功必须 remember**。以前这里 return 了却没记 grantedRoots，
        //     于是 `PosterBoardContainer.viaHotd0g` 的 `hasGranted(Containers/Data)`
        //     恒为 false —— 最快的那条容器定位途径被自己关掉，只剩 inode 全盘扫描，
        //     扫几百个候选每个都要一次 XPC，30 秒窗口内必然扫不出来，
        //     表现就是「自检显示通了，导入却说没找到可写壁纸库」。
        if hd_mcm_ready() && !siriEntitled {
            lines.append("MCM: \(mcmReport)")
            let m = mcmGrant(containersDataRoot)
            lines.append("MCM grant \(containersDataRoot) ok=\(m.ok) — \(m.detail)")
            if m.ok {
                noteGrantedRoot(containersDataRoot)
                return (true, "容器目录已可读写（MobileHouseArrest）", lines)
            }
        } else if hd_mcm_ready() && siriEntitled {
            lines.append("MCM: 已就位，但本进程带 siri —— 按 hotd0g 走，MCM 不抢")
        }

        guard isSupportedOS else {
            return (false, "\(osText) 不在 hotd0g 支持范围（iOS 15.0 – 27.3 RC）", lines)
        }
        let conn = connectIfNeeded()
        lines.append("connect ok=\(conn.ok) state=\(conn.state) — \(conn.detail)")
        if !conn.ok {
            // build256：连不上就留个带时间戳的记录，调度器下次会把旧通道放回来兜底。
            WallpaperChannelPreference.markHotd0gConnectFailed()
            // 连接判死时也把 grant 走一遍 —— 上游的 photos 那条路在连接可用时
            // 会给出自己的错误码，比一层"连不上"具体得多。
            let probe = grant(containersDataRoot, skipConnectGate: true)
            lines.append("grant \(containersDataRoot) ok=\(probe.ok) stage=\(probe.stage) — \(probe.detail)")
            return (false, conn.detail, lines)
        }
        WallpaperChannelPreference.clearHotd0gConnectFailed()

        let g = grant(containersDataRoot)
        lines.append("grant \(containersDataRoot) ok=\(g.ok) stage=\(g.stage) — \(g.detail)")
        guard g.ok else { return (false, g.detail, lines) }
        return (true, "容器目录已可读写（\(g.stage)）", lines)
    }

    /// 已经拿到某个目录（或它的上级）的扩展了吗？给容器定位用。
    static func hasGranted(_ rawPath: String) -> Bool {
        isCovered(normalize(rawPath))
    }

    // MARK: 三条上游路径

    private static func fromPhotos(_ path: String) -> Grant {
        guard let raw = hd_photos_grant(path) else {
            return Grant(ok: false, stage: "photos", detail: "没有返回")
        }
        let ok = num(raw["ok"]) == 1
        if ok {
            let resolved = str(raw["standardizedResolvedPath"])
            let matches = num(raw["urlMatches"]) == 1 ? "路径一致" : "路径不一致"
            return Grant(ok: true, stage: "photos",
                         detail: "PhotosFileProvider 穿越成功（\(resolved)，\(matches)）")
        }
        let first = firstText(raw, ["error", "state", "detail"])

        // ★ build261：不在 Media / Containers 两个根里的路径（系统调整要用的
        // MobileGestalt 缓存、温控开关、系统偏好）走通用穿越：爬 1–8 层逐个验。
        if path.hasPrefix("/private/var/") {
            guard let gen = hd_traverse_grant(path) else {
                return Grant(ok: false, stage: "traverse", detail: first)
            }
            if num(gen["ok"]) == 1 {
                return Grant(ok: true, stage: "traverse",
                             detail: str(gen["detail"]).isEmpty
                                ? "通用穿越成功" : str(gen["detail"]))
            }
            let second = firstText(gen, ["error", "detail"])
            return Grant(ok: false, stage: "traverse",
                         detail: "photos：\(first)；通用穿越：\(second)")
        }
        return Grant(ok: false, stage: "photos", detail: first)
    }

    private static func fromFid(_ path: String) -> Grant {
        guard let raw = hd_fid_grant(path) else {
            return Grant(ok: false, stage: "fid", detail: "没有返回")
        }
        let ok = num(raw["ok"]) == 1
        if ok {
            let ino = str(raw["ino"])
            let stage = str(raw["stage"])
            return Grant(ok: true, stage: "fid",
                         detail: "LocalStorage fid=\(ino) 成功（\(stage)，\(str(raw["resolved"]))）")
        }
        return Grant(ok: false, stage: "fid", detail: firstText(raw, ["detail", "error"]))
    }

    private static func fromBookmark(_ path: String) -> Grant {
        guard let raw = hd_grant(path) else {
            return Grant(ok: false, stage: "bookmark", detail: "没有返回")
        }
        let ok = num(raw["ok"]) == 1
        if ok {
            let token = str(raw["tokenClass"])
            let gained = num(raw["gainedAccess"]) == 1 ? "新增权限" : "原本就能访问"
            return Grant(ok: true, stage: "bookmark",
                         detail: "书签解析成功（\(token)，\(gained)）")
        }
        let stage = str(raw["stage"])
        var detail = firstText(raw, ["error", "detail"])
        if detail.isEmpty { detail = "解析失败" }
        return Grant(ok: false, stage: "bookmark",
                     detail: stage.isEmpty ? detail : "\(stage)：\(detail)")
    }

    // MARK: 缓存

    private static func region(of path: String) -> Region {
        if path == containersDataRoot || path.hasPrefix(containersDataRoot + "/") {
            return .containers
        }
        if path.hasPrefix("/private/var/mobile/Containers") { return .containers }
        if path == mediaRoot || path.hasPrefix(mediaRoot + "/") { return .media }
        if path == libraryRoot || path.hasPrefix(libraryRoot + "/") { return .library }
        return .other
    }

    private static func remember(_ path: String) {
        lock.lock()
        if !grantedRoots.contains(path) { grantedRoots.append(path) }
        lock.unlock()
    }

    /// ★ build278：给「不走 `grant()` 但确实签到了目录」的分支用。
    /// `prepareForWallpaper` 的 MCM 直通就是这种：它自己签了 Containers/Data，
    /// 但没经过 `grant()` 的 remember，于是后续容器定位以为没权限。
    static func noteGrantedRoot(_ path: String) {
        let normalized = normalize(path)
        guard !normalized.isEmpty else { return }
        remember(normalized)
    }

    private static func coveringRoot(_ path: String) -> String? {
        lock.lock()
        let roots = grantedRoots
        lock.unlock()
        return roots.first { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// 缓存只说明「签过」，真正能不能访问还得问一次文件系统 ——
    /// extension 是按路径签的，个别系统版本只对字面路径生效（不递归）。
    ///
    /// ★ build291：必须同时问**可写**。
    ///
    /// 旧判据只有 `R_OK`，于是「只读的 wrapper」或「签在父目录、对这一层不递归」
    /// 这两种扩展都被当成「已覆盖」→ `grant()` 直接回 `reuse`、根本不重新签 →
    /// 自检显示「可读写」，真正建/拷文件时变成 `NSFileWriteNoPermission`（513）。
    /// 这就是「第一次导入成功、第二次失败」的入口：第一次是真签的那轮，
    /// 第二次命中这份假缓存。写一次（`W_OK`）才是不含糊的判据。
    private static func isCovered(_ path: String) -> Bool {
        guard coveringRoot(path) != nil else { return false }
        return access(path, R_OK) == 0 && access(path, W_OK) == 0
    }

    /// ★ build291：作废「覆盖这条路径」的记录，逼下一次 `grant()` 真去签一遍。
    ///
    /// 写入被拒（413/513）或探针写不进时调用。删除父级 root 是有意的：
    /// 覆盖记录本来就是「签过这一片」，既然这片签了却写不动，它就不该继续生效。
    static func forgetGrant(_ rawPath: String) {
        let path = normalize(rawPath)
        guard !path.isEmpty else { return }
        lock.lock()
        let before = grantedRoots.count
        grantedRoots.removeAll { path == $0 || path.hasPrefix($0 + "/") }
        let after = grantedRoots.count
        lock.unlock()
        DiagLog.append("hotd0g: 作废覆盖记录 \(path)（\(before) → \(after) 条），下次重新取权")
    }

    // MARK: 取值

    private static func num(_ value: Any?) -> Int {
        if let number = value as? NSNumber { return number.intValue }
        if let value = value as? Bool { return value ? 1 : 0 }
        if let value = value as? Int { return value }
        return 0
    }

    private static func str(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    private static func firstText(_ raw: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            let text = str(raw[key])
            if !text.isEmpty, text != "none" { return text }
        }
        return ""
    }
}
