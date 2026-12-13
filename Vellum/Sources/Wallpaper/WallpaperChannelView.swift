//
//  WallpaperChannelView.swift
//  Vellum
//
//  fix54：「设置 › 壁纸通道」自检页。
//
//  以前导入失败时，日志里只有一句「本机直写不可用」，用户根本没法判断
//  到底是**没权限**、**容器选错**、还是**写进去了系统不认**。这一页把
//  三种情况分开显示，并且把 iOS 27.2 的 class-2 回退做成可以手动开关。
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// fix62：ViewBuilder 里不写局部 let、也不对 tuple 用 key path（SWIFT_VERSION 5.0 的坑）。
private struct ChannelProbeRow: Identifiable {
    let id: Int
    let number: Int
    let outcome: ChannelProbeOutcome
}

struct WallpaperChannelView: View {
    @EnvironmentObject private var vm: AppViewModel

    @State private var report: DirectWallpaperStore.ChannelReport?
    @State private var probeVersion = ""
    @State private var class2On = MCM27.class2OptIn
    @State private var class2Disabled = MCM27.class2Disabled
    @State private var autoDefault = MCM27.class2AutoDefault
    @State private var isProbing = false
    @State private var refreshLog: String = ""
    @State private var localOnly = WallpaperChannelPreference.localOnly
    @State private var localOnlyIsDefault = UserDefaults.standard
        .object(forKey: "vellum.wallpaper.localOnly") == nil
    @State private var copiedHint = ""
    @State private var runMode = WallpaperRunMode.current
    @State private var runModeIsDefault = WallpaperRunMode.isDefault
    @State private var probeOutcomes: [ChannelProbeOutcome] = []
    @State private var isDryRunning = false
    // build254：hotd0g 自检 + 旧沙盒逃逸兜底开关
    @State private var legacyOff = WallpaperChannelPreference.legacyEscapesDisabled
    @State private var legacyIsDefault = WallpaperChannelPreference.legacyIsDefault
    @State private var hotd0gText = ""
    @State private var isHotd0gProbing = false

    /// ★ build275：自检前那一步「先查一次容器」的结果，原样显示在界面上。
    @State private var containerNote = ""

    // ★ build290：手动容器路径 / 缓存迁移
    @State private var manualPath = ""
    @State private var manualNote = ""
    @State private var isAdopting = false

    // ★ build279：载体文件夹（blobswap 的必选项）
    @State private var showCarrierPicker = false
    @State private var carrierNote = ""

    var body: some View {
        List {
            verdictSection
            containerSection
            hotd0gSection
            runModeSection
            dryRunSection
            tunnelSection
            channelSection
            class2Section
            actionSection
        }
        .navigationTitle("壁纸通道")
        .compatInlineTitle()
        .onAppear(perform: probe)
    }

    // MARK: - ★ build290 · 容器路径（手动 / 缓存）

    private var containerSection: some View {
        Section {
            TextField("/private/var/mobile/Containers/Data/Application/…",
                      text: $manualPath)
                .font(.footnote.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            Button {
                adoptManualContainer()
            } label: {
                Label(isAdopting ? "正在验证…" : "验证这条路径并使用",
                      systemImage: "checkmark.seal")
            }
            .disabled(isAdopting
                      || manualPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button {
                UIPasteboard.general.string = vm.posterBoardContainer
                manualNote = vm.posterBoardContainer.isEmpty
                    ? "现在还没有缓存的容器路径。"
                    : "已复制当前容器路径，可以直接粘给另一台机器。"
            } label: {
                Label("复制当前容器路径", systemImage: "doc.on.doc")
            }

            Button(role: .destructive) {
                manualNote = vm.clearContainerCache()
                report = nil
                containerNote = ""
            } label: {
                Label("清空容器缓存", systemImage: "trash")
            }

            if !manualNote.isEmpty {
                Text(manualNote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("容器路径（手动）")
        } footer: {
            Text("一般不用动。自动定位不到的机器（新系统把容器枚举整条堵死、"
                 + "hotd0g 自检却显示可用），把以前成功过的那条路径粘进来就能直接用 —— "
                 + "这条路径不参与任何枚举，只要求系统肯给你读写权限。")
        }
    }

    private func adoptManualContainer() {
        guard !isAdopting else { return }
        isAdopting = true
        let path = manualPath
        Task { @MainActor in
            let outcome = await vm.adoptManualContainer(path)
            manualNote = outcome.note
            isAdopting = false
            if outcome.ok {
                probe()
            }
            DiagLog.append("channel-view: manual container ok=\(outcome.ok) \(path)")
        }
    }

    // MARK: - build254 · hotd0g 沙盒逃逸

    private var hotd0gSection: some View {
        Section {
            CompatLabeled("系统", value: Hotd0g.osText)
            CompatLabeled("支持范围", value: Hotd0g.isSupportedOS
                          ? "在范围内（iOS 15.0 – 27.3 RC）"
                          : "超出 hotd0g 声明范围，仍可实测")
            CompatLabeled("需要什么", value: "什么都不需要：免 entitlement / 免企业证书 / 免配对 / 免隧道")

            // ★ build279：载体文件夹 —— blobswap 的**必选项**，不是可选优化。
            //   上游 `AppState.issue_token()` 在没有载体时直接拒绝出 token，
            //   弹窗要求用户从「我的 iPhone」选一个文件夹；选完才继续。
            //   Vellum 之前一直在自动猜载体（CloudDocs / 自家容器），
            //   猜出来的 domain 与穿越串的层级对不上 —— 这就是「连接通了、
            //   自检绿灯、导入还是失败」的最后一块拼图。
            Button {
                showCarrierPicker = true
            } label: {
                Label(Hotd0g.hasCarrier ? "更换载体文件夹" : "手动选择载体文件夹",
                      systemImage: "folder.badge.plus")
            }
            Button {
                let ok = Hotd0g.autoCarrierIfNeeded()
                carrierNote = ok
                    ? "已自动使用 Vellum 文件夹：\(Hotd0g.carrierPath)"
                    : "自动创建没成功，用上面的手动选择。"
            } label: {
                Label("自动使用 Vellum 文件夹", systemImage: "wand.and.stars")
            }
            if Hotd0g.carrierPath.isEmpty {
                Text("一般不用你管：装机后第一次启动、以及每次导入前都会自动准备好"
                     + "（用 App 自己的「文件 › 我的 iPhone › Vellum」）。"
                     + "只有自动失败时才会在导入时弹窗让你手选。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("载体：\(Hotd0g.carrierPath)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button(role: .destructive) {
                    Hotd0g.clearCarrierFolder()
                    carrierNote = "已清除载体。"
                } label: {
                    Label("清除载体", systemImage: "trash")
                }
            }
            if !carrierNote.isEmpty {
                Text(carrierNote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Button {
                runHotd0gProbe()
            } label: {
                Label(isHotd0gProbing ? "正在实测…" : "实测 hotd0g 逃逸（只探测，不写文件）",
                      systemImage: "lock.open")
            }
            .disabled(isHotd0gProbing)

            if !hotd0gText.isEmpty {
                Text(hotd0gText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(isOn: Binding(
                get: { !legacyOff },
                set: { allowed in
                    legacyOff = !allowed
                    legacyIsDefault = false
                    WallpaperChannelPreference.legacyEscapesDisabled = !allowed
                    DiagLog.append("channel-view: legacyEscapesDisabled=\(!allowed)")
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("允许多通道依次尝试")
                    Text(legacyOff ? "已关闭：只跑 hotd0g 一条"
                                   : "已放开（默认）：hotd0g 第 1，失败自动切 WorseQuery / class-13 等旧通道")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if !legacyIsDefault {
                Button {
                    WallpaperChannelPreference.resetLegacyToDefault()
                    legacyOff = WallpaperChannelPreference.legacyEscapesDisabled
                    legacyIsDefault = true
                } label: {
                    Label("恢复默认（hotd0g 优先，其余按序）", systemImage: "arrow.uturn.backward")
                }
            }

            if WallpaperChannelPreference.hotd0gConnectFailed {
                Label {
                    Text("上次实测 hotd0g 连不上 siriactionsd"
                         + "（\(WallpaperChannelPreference.hotd0gConnectFailedText)），"
                         + "导入时会临时把旧通道放回队列兜底，hotd0g 仍排第一。")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.caption2)
                .foregroundStyle(.orange)
            }
        } header: {
            Text("沙盒逃逸")
        } footer: {
            Text("兼容模式 / 完整模式改为只跑 hotd0g（siriactionsd 书签 + PhotosFileProvider 穿越）。"
                 + "旧的 class-7 租约、class-13 穿越、回环隧道、内核链没有删除，默认不进调度队列；"
                 + "hotd0g 在这台机器上不灵时，可以打开上面的开关把它们放回队列后面。"
                 + "内置库导入 / 完整备份导入走的是回环隧道，本轮没有改动。")
        }
        .fileImporter(isPresented: $showCarrierPicker,
                      allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                if Hotd0g.setCarrierFolder(url) {
                    carrierNote = "已设为载体：\(url.path)（下一次实测 / 导入会用它）"
                } else {
                    carrierNote = "这个文件夹存不下来，换一个再试（建议在「我的 iPhone」下新建）。"
                }
            case .failure(let error):
                carrierNote = "选择失败：\(error.localizedDescription)"
            }
        }
    }

    private func runHotd0gProbe() {
        guard !isHotd0gProbing else { return }
        isHotd0gProbing = true
        Task { @MainActor in
            var lines: [String] = []
            // ★ build282：每一行都立刻推给界面。
            //
            // 旧版是全部跑完才 set 一次 `hotd0gText` —— hotd0g 不灵时这条链
            // 要串行撞完 photos / fid / bookmark 三档超时，界面从头到尾只有
            // 一个「正在实测…」，用户看到的就是「一直在检测」，也拿不到
            // 任何可以反馈的信息。新版每过一步就刷新一次，卡在哪一眼可见。
            // 直接赋值、不用嵌套函数：View 是 struct，嵌套函数里改 @State
            // 在部分 Swift 版本上会报 escaping/mutating self，不值得冒这个险。

            let osLine = "环境：\(Hotd0g.osText) · \(DeviceChannelProfile.current().edition.title)"
            lines.append(osLine)

            // ⓪ ★ build282：签名体检放最前面。
            //   它是「iPhone 15 秒通、iPhone 11 一直转圈」最可能的分叉点：
            //   siri=0 时后面每一档都是必然超时，先看一眼就能省掉几十秒。
            let signing = Hotd0g.signingInfo()
            for (index, line) in signing.lines.enumerated() {
                lines.append(index == 0 ? "⓪ " + line : "   " + line)
            }
            hotd0gText = lines.joined(separator: "\n") + "\n⏳ 正在连接 siriactionsd…"

            if !signing.hotd0gViable {
                lines.append("❌ hotd0g 在这台手机上必然进不去 —— 卡在签名，不是漏洞。")
                if signing.wildcard {
                    lines.append("   原因：签名用的是通配符 App ID（\(signing.appID)）。")
                    lines.append("       SiriKit 只认显式 App ID，通配符一定被 siriactionsd 拒收。")
                    lines.append("   处置：签名时选一份**显式**的 App ID（跟包名一致的），并勾上 Siri 能力。")
                } else if !signing.match {
                    lines.append("   原因：签名里的 App ID（\(signing.appIDBundle)）与 App 包名"
                                 + "（\(signing.bundleID)）不一致。")
                    lines.append("   处置：签名工具里**不要勾「修改 Bundle ID」**，"
                                 + "让两边保持同一个值再签。")
                } else {
                    lines.append("   原因：签名没带 com.apple.developer.siri，也没有 MCM 身份"
                                 + "（证书类型：\(signing.certKind)）。")
                    lines.append("   处置：换一份带 Siri 能力的证书 / 描述文件重签。"
                                 + "免费 Apple ID 的个人团队不支持 Siri 能力，多半是这个原因。")
                }
                lines.append("   临时可用：打开下面的「允许旧沙盒逃逸兜底」，用旧通道导入"
                             + "（本机已自动放回队列，装上直接导入也会走它）。")
                let text = lines.joined(separator: "\n")
                Hotd0g.writeProbeReport(text)
                hotd0gText = text
                isHotd0gProbing = false
                DiagLog.append("channel-view: hotd0g probe 提前结束（签名不具备准入）")
                return
            }

            // ① 每次都从干净连接开始，避免把上一次的失败结果复用出来。
            let connStep = await Task.detached(priority: .userInitiated) {
                () -> (conn: Hotd0g.Grant, state: String, bootstrap: String) in
                let c = Hotd0g.connectIfNeeded(force: true)
                let state = c.ok ? "" : Hotd0g.connectionState()
                let bootstrap = c.ok ? "" : Hotd0g.bootstrapSummary()
                return (c, state, bootstrap)
            }.value
            let conn = connStep.conn
            lines.append("① 连接 siriactionsd：\(conn.ok ? "成功" : "失败")（\(conn.state)）— \(conn.detail)")
            if !conn.catalog.isEmpty {
                lines.append("   系统里的快捷指令 daemon：\(conn.catalog)")
            }
            if !conn.ok {
                lines.append("   链路状态：\(connStep.state)")
                // build257：从 launchd 侧再问一次，区分「沙盒不放行」还是「daemon 自己挂断」。
                lines.append("   launchd 检查：\(connStep.bootstrap)")
            }
            hotd0gText = lines.joined(separator: "\n") + "\n⏳ 正在预热 Containers/Data（拿到权限后容器定位才会快）…"

            // ② 预热：把 `Containers/Data` 签下来（后面列目录/定位容器都靠它）。
            let base = await Task.detached(priority: .userInitiated) {
                Hotd0g.prepareForWallpaper()
            }.value
            lines.append("② 容器目录：\(base.ok ? "可读写" : "失败") — \(base.detail)")
            for line in base.log { lines.append("   " + line) }
            if base.ok {
                WallpaperChannelRouter.activate(.hotd0g)
            }
            hotd0gText = lines.joined(separator: "\n") + "\n⏳ 正在定位 PosterBoard 容器…"

            // ★ build275 ③ 上一步：先查一次容器路径。
            //   放在 ② 之后是有意为之 —— `hotd0g-scan` 那条途径必须先有 Containers/Data
            //   的扩展才列得动目录，顺序反了就永远扫不到。
            let resolved = await vm.ensurePosterBoardContainerForSelfCheck()
            containerNote = resolved.note
            if resolved.container.isEmpty {
                lines.append("③ 容器路径：缺失 —— 缺少 PosterBoard 容器路径")
                lines.append("   \(resolved.note)")
                lines.append("④ 壁纸库容器：跳过（没有容器路径，签权无从谈起）")
            } else {
                lines.append("③ 容器路径：\(resolved.container)")
                lines.append("   \(resolved.note)")
                hotd0gText = lines.joined(separator: "\n") + "\n⏳ 正在给壁纸库容器取权限…"
                let grant = await Task.detached(priority: .userInitiated) {
                    Hotd0g.grant(resolved.container)
                }.value
                lines.append("④ 壁纸库容器：\(grant.ok ? "可读写" : "失败")（\(grant.stage)）— \(grant.detail)")

                // ★ build278：④ 只证明「daemon 给了 wrapper」，不证明「写得动」。
                //   以前自检到这里就结束了，用户看到全绿、导入照样失败。
                //   这里补两条真正跟导入同判据的检查：库是不是 live + 真写一次。
                let kind = await Task.detached(priority: .userInitiated) {
                    DirectWallpaperStore.storeKind(at: resolved.container)
                }.value
                lines.append("⑤ 库类型：\(kindText(kind))")
                if case .live = kind {
                    hotd0gText = lines.joined(separator: "\n") + "\n⏳ 正在真写一次探针文件…"
                    let probe = await Task.detached(priority: .userInitiated) {
                        DirectWallpaperStore.probeWrite(containerPath: resolved.container)
                    }.value
                    lines.append("⑥ 真实写入探针：\(probe)")
                    if probe.hasPrefix("通过") {
                        lines.append("   ✅ 与导入同判据的三项全过，导入应当能落盘。")
                    } else {
                        lines.append("   ❌ 这一项才是导入失败的原因 —— 上面的「可读写」只是拿到了 wrapper，"
                                     + "真正写文件时不成立。")
                    }
                } else {
                    lines.append("   ❌ 这份库不是 live（没有 SQLite / 画廊索引），写进去系统也不会认。"
                                 + "导入会报「只找到无系统索引的壁纸库副本」。")
                }
            }

            // ★ build273：这里原来有一行「隔离探针 getVoiceShortcuts」。
            //   那是我自己加的东西，M7C10 / hotd0g 上游根本没有：它每点一次实测就
            //   额外开一条连接去调一个需要权限校验的方法，被拒时 daemon 会把
            //   整条连接 cancel —— 于是后面所有 resolveBookmarkData 全部 4097。
            //   上游的判活方式是「在唯一那条连接上发一个 resolveBookmarkData」，
            //   所以这里把探针整段删掉，不再制造第二条连接。
            let text = lines.joined(separator: "\n")
            // build258：点一次「实测」也把完整自检落盘 —— 主日志会被裁，
            // 这个文件不会，事后排查有据可查。
            Hotd0g.writeProbeReport(text)
            hotd0gText = text
            isHotd0gProbing = false
            DiagLog.append("channel-view: hotd0g probe "
                           + text.replacingOccurrences(of: "\n", with: " | "))
        }
    }

    // MARK: - fix62 运行模式

    private var runModeSection: some View {
        Section {
            Picker("运行模式", selection: Binding(
                get: { runMode },
                set: { newValue in
                    runMode = newValue
                    runModeIsDefault = false
                    WallpaperRunMode.current = newValue
                    DiagLog.append("channel-view: runMode=\(newValue.rawValue)")
                }
            )) {
                ForEach(WallpaperRunMode.allCases) { mode in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mode.title)
                        Text(mode.detail).font(.caption2).foregroundStyle(.secondary)
                    }
                    .tag(mode)
                }
            }
            if !runModeIsDefault {
                Button {
                    WallpaperRunMode.resetToDefault()
                    runMode = WallpaperRunMode.current
                    runModeIsDefault = true
                } label: {
                    Label("恢复默认（兼容模式）", systemImage: "arrow.uturn.backward")
                }
            }
            CompatLabeled("版本包", value: DeviceChannelProfile.current().edition.title)
        } header: {
            Text("通道调度")
        }
    }

    // MARK: - fix62 全通道实测

    private var probeRows: [ChannelProbeRow] {
        probeOutcomes.enumerated().map {
            ChannelProbeRow(id: $0.offset, number: $0.offset + 1, outcome: $0.element)
        }
    }


    private var dryRunSection: some View {
        Section {
            Button {
                runDryRun()
            } label: {
                Label(isDryRunning ? "正在实测…" : "实测全部通道（只探测，不写壁纸）",
                      systemImage: "waveform.path.ecg")
            }
            .disabled(isDryRunning)
            if !containerNote.isEmpty {
                Text(containerNote)
                    .font(.caption2)
                    .foregroundStyle(vm.posterBoardContainer.isEmpty ? Color.orange : Color.secondary)
            }
            ForEach(probeRows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Image(systemName: row.outcome.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(row.outcome.ok ? Color.green : Color.orange)
                        Text("\(row.number). \(row.outcome.channel.title)")
                            .font(.caption.weight(.medium))
                    }
                    Text(row.outcome.detail).font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("通道自检")
        }
    }

    private func runDryRun() {
        guard !isDryRunning else { return }
        isDryRunning = true
        Task { @MainActor in
            // ★ build275 上一步：先把容器路径查一次，再逐通道实测。
            let resolved = await vm.ensurePosterBoardContainerForSelfCheck()
            containerNote = resolved.note
            let container = resolved.container
            let outcomes = await Task.detached(priority: .userInitiated) {
                WallpaperChannelRouter.dryRun(containerPath: container)
            }.value
            probeOutcomes = outcomes
            isDryRunning = false
            DiagLog.append("channel-view: dry-run done \(outcomes.count) channels, "
                           + "ok=\(outcomes.filter { $0.ok }.count) container="
                           + (container.isEmpty ? "(缺失)" : container))
        }
    }

    // MARK: - 回环隧道

    private var tunnelSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { localOnly },
                set: { newValue in
                    localOnly = newValue
                    localOnlyIsDefault = false
                    WallpaperChannelPreference.localOnly = newValue
                    DiagLog.append("channel-view: localOnly=\(newValue)")
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("只用本机通道")
                    Text(localOnly ? "回环隧道已停用" : "回环隧道可用作兜底")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if !localOnlyIsDefault {
                Button {
                    WallpaperChannelPreference.resetToDefault()
                    localOnly = WallpaperChannelPreference.localOnly
                    localOnlyIsDefault = true
                } label: {
                    Label("恢复按系统默认", systemImage: "arrow.uturn.backward")
                }
            }
        } header: {
            Text("回环隧道")
        }
    }

    // MARK: - 结论

    private var verdictSection: some View {
        Section {
            CompatLabeled("系统", value: probeVersion)
            CompatLabeled("容器路径", value: vm.posterBoardContainer.isEmpty
                          ? "没有（自检会先查一次）" : vm.posterBoardContainer)

            if !containerNote.isEmpty {
                Text(containerNote)
                    .font(.caption2)
                    .foregroundStyle(vm.posterBoardContainer.isEmpty ? Color.orange : Color.secondary)
            }

            if let report {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: report.direct ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(report.direct ? Color.green : Color.orange)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(report.headline)
                            .font(.subheadline.weight(.semibold))
                        Text(report.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                CompatLabeled("库类型", value: kindText(report.storeKind))
            } else {
                Text(isProbing ? "正在检查…" : "还没检查。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("现在的结论")
        }
    }

    // MARK: - 新通道

    private var channelSection: some View {
        Section {
            CompatLabeled("用的通道", value: MCM27.channelLabel)
            CompatLabeled("app group", value: MCM27.hasAppGroup ? MCM27.groupID : "没有")
            CompatLabeled("上次结果", value: lastResultText)
        } header: {
            Text("iOS 27.2 新通道")
        }
    }

    // MARK: - class-2 回退

    private var class2Section: some View {
        Section {
            Toggle(isOn: Binding(
                get: { class2On },
                set: { newValue in
                    class2On = newValue
                    MCM27.class2OptIn = newValue
                    class2Disabled = MCM27.class2Disabled
                    probe()
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("允许 class-2 回退")
                    Text(autoDefault ? "这台系统的默认值：开" : "这台系统的默认值：关")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if class2Disabled {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "bolt.trianglebadge.exclamationmark.fill")
                        .foregroundStyle(.orange)
                    Text("连续两次没走完（App 被系统杀掉），已自动关掉。点下面的「重新启用」可以再试一次。")
                        .font(.caption)
                }
            }
        } header: {
            Text("class-2 回退")
        }
    }

    // MARK: - 动作

    private var actionSection: some View {
        Section {
            Button {
                probe()
            } label: {
                Label("重新检查", systemImage: "arrow.clockwise")
            }
            .disabled(isProbing)

            Button {
                MCM27.resetClass2()
                class2Disabled = MCM27.class2Disabled
                class2On = MCM27.class2OptIn
                probe()
            } label: {
                Label("重新启用 class-2 回退", systemImage: "arrow.counterclockwise.circle")
            }

            Button {
                let outcome = PosterBoardRefresher.restartPosterBoard()
                refreshLog = outcome.ok
                    ? "已重启：\(outcome.detail)"
                    : "没成功：\(outcome.detail)"
                DiagLog.append("channel-view: refresh \(outcome.detail) ok=\(outcome.ok)")
            } label: {
                Label("本机重启 PosterBoard", systemImage: "bolt.horizontal.circle")
            }

            if !refreshLog.isEmpty {
                Text(refreshLog)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                UIPasteboard.general.string = diagnosticText
                copiedHint = "已复制，直接发给开发者就行。"
            } label: {
                Label("复制通道诊断", systemImage: "doc.on.doc")
            }

            if !copiedHint.isEmpty {
                Text(copiedHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("动作")
        }
    }

    // MARK: - 逻辑

    private func probe() {
        guard !isProbing else { return }
        isProbing = true
        let version = ProcessInfo.processInfo.operatingSystemVersion
        probeVersion = "iOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"

        Task { @MainActor in
            // ★ build275 上一步：先把容器路径查一次（缓存 → 本机枚举 → hotd0g 授权后再枚举）。
            //   自检原来直接读缓存，没导入过壁纸就永远显示「没有容器路径」。
            // ★ build282：容器备注后面追加签名结论 —— 「15 秒过 / 11 一直转圈」
            //   最省时间的区分点就是 siri=1/0，不该藏进实测才看。
            let signing = Hotd0g.signingInfo()
            // ★ build282：签名两者都没有时不要再去枚举容器 ——
            //   那一步每个候选都要撞一次 XPC 超时，纯属白等 20 秒。
            if !signing.siri && !signing.mcm {
                containerNote = "签名不可用：\(signing.verdict)"
                report = DirectWallpaperStore.ChannelReport(
                    direct: false, storeKind: .none,
                    channel: MCM27.channelLabel,
                    headline: "这台手机的签名用不了 hotd0g —— \(signing.verdict)",
                    detail: "处置：App ID 改成显式（不要通配符）、勾上 Siri 能力后重新签名安装；"
                          + "或者打开「允许旧沙盒逃逸兜底」用旧通道。")
                isProbing = false
                DiagLog.append("channel-view: probe 跳过容器枚举（签名不可用）\(signing.verdict)")
                return
            }
            let resolved = await vm.ensurePosterBoardContainerForSelfCheck()
            containerNote = resolved.note + " ｜ " + signing.verdict
            let result = await Task.detached(priority: .userInitiated) {
                DirectWallpaperStore.resetChannelCache()
                return DirectWallpaperStore.diagnose(containerPath: resolved.container)
            }.value
            report = result
            isProbing = false
        }
    }

    private var lastResultText: String {
        let code = MCM27.lastCode
        if code >= 0 { return "成功（handle \(code)）" }
        let detail = MCM27.lastDetail
        return detail.isEmpty ? "失败 \(code)" : "失败 \(code)：\(detail)"
    }

    /// 一次性复制出来的一段诊断，方便直接发给开发者定位。
    private var diagnosticText: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var lines: [String] = []
        lines.append("Vellum 壁纸通道诊断")
        lines.append("系统：iOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
        lines.append("容器：\(vm.posterBoardContainer.isEmpty ? "(空)" : vm.posterBoardContainer)")
        if !containerNote.isEmpty { lines.append(containerNote) }
        lines.append("通道策略：\(localOnly ? "只用本机（隧道停用）" : "本机优先，可走隧道")")
        let profile = DeviceChannelProfile.current()
        lines.append("版本包：\(profile.edition.title)")
        lines.append("运行模式：\(WallpaperRunMode.current.title)")
        lines.append("设备：\(profile.productType) · \(profile.osText)")
        // ★ build282：签名体检。这一行是「同一条链路两台机器结果不同」的第一判据。
        let signing = Hotd0g.signingInfo()
        lines.append("签名 App ID：\(signing.appID.isEmpty ? "(读不到)" : signing.appID)")
        lines.append("签名包名：\(signing.bundleID) · Team \(signing.team.isEmpty ? "(未知)" : signing.team)"
                     + " · siri=\(signing.siri ? 1 : 0) · MCM=\(signing.mcm ? 1 : 0)")
        lines.append("签名结论：\(signing.verdict)")
        if !probeOutcomes.isEmpty {
            lines.append("通道自检：")
            for (i, item) in probeOutcomes.enumerated() {
                lines.append("  \(i + 1). \(item.channel.title) \(item.ok ? "可用" : "不可用")：\(item.detail)")
            }
        }
        if let report {
            lines.append("结论：\(report.headline)")
            lines.append("细节：\(report.detail)")
            lines.append("库类型：\(kindText(report.storeKind))")
        } else {
            lines.append("结论：还没检查")
        }
        lines.append("新通道：\(MCM27.channelLabel)")
        lines.append("状态：\(MCM27.statusSummary)")
        lines.append("最后错误码：\(MCM27.lastCode)")
        lines.append("最后原因：\(MCM27.lastDetail.isEmpty ? "(无)" : MCM27.lastDetail)")
        lines.append("class-2：\(class2StateText)")
        if !refreshLog.isEmpty { lines.append("本机重启：\(refreshLog)") }
        return lines.joined(separator: "\n")
    }

    private var class2StateText: String {
        if class2Disabled { return "已被自动禁用（连续两次中断）" }
        let auto = autoDefault ? "默认开" : "默认关"
        return class2On ? "开着（\(auto)）" : "关着（\(auto)）"
    }

    private func kindText(_ kind: DirectWallpaperStore.PosterStoreKind) -> String {
        switch kind {
        case .live: return "live（系统在读）"
        case .mirrorOnly: return "mirror（只有镜像，系统不读）"
        case .none: return "空的"
        }
    }
}
