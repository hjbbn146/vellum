//
//  ContentView.swift
//  SigCheck
//
//  一屏看完：这台手机上的这个 App，到底是「谁」签的。
//

import SwiftUI
import UIKit
import WebKit

struct ContentView: View {
    @State private var snap = SigningProbe.snapshot()
    @State private var copiedHint = ""
    /// 1.2：刚复制成功的那一项（目前只有 "appid"），行尾图标临时换成对勾。
    @State private var copiedKey = ""
    /// 1.2：签名里的全部权限，进页面时读一次。
    @State private var entitlements: [(String, String)] = []
    /// 1.2：权限卡片默认收起。
    @State private var showEntitlements = false
    /// 1.1：底部群聊入口。
    @State private var showChat = false

    private var systemLine: String {
        let device = UIDevice.current
        return "\(device.model) · \(device.systemName) \(device.systemVersion)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                identityCard
                abilityCard
                entitlementsCard
                verdictCard
                actionRow
                noteCard
                chatCard
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .onAppear {
            snap = SigningProbe.snapshot()
            entitlements = SigningProbe.allEntitlements()
        }
        .sheet(isPresented: $showChat) {
            ChatWebSheet()
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: snap.hotd0gViable ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(snap.hotd0gViable ? Color.green : Color.orange)
                Text("签名查询")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
            }
            Text(systemLine)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, 2)
    }

    // MARK: - 身份

    private var identityCard: some View {
        card {
            VStack(alignment: .leading, spacing: 14) {
                label("签名身份 application-identifier")
                Text(snap.appID.isEmpty ? "（读不到）" : snap.appID)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                compareRow(title: "App 包名",
                           value: snap.bundleID.isEmpty ? "（未知）" : snap.bundleID,
                           ok: true)

                // 1.2（老板 2026-12-13）：App ID 单独一行，点一下就只复制这个值。
                //   上一版只能整份报告一起复制，从一大段里挑 ID 太麻烦。
                copyableRow(title: "签名里的 App ID",
                            value: snap.appIDBundle.isEmpty ? "（读不到）" : snap.appIDBundle)

                statusPill(match: snap.match, wildcard: snap.wildcard)

                Divider()

                metaRow("Team ID", snap.team.isEmpty ? "（读不到）" : snap.team)
                metaRow("证书类型", snap.certKind)
                metaRow("keychain", snap.keychain.isEmpty ? "（无）" : snap.keychain)
            }
        }
    }

    private func compareRow(title: String, value: String, ok: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(LocalizedStringKey(title))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(width: 108, alignment: .leading)
            Text(value)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(ok ? Color.primary : Color.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 可复制行（1.2）

    /// 点整行 = 往剪贴板只写这一个值，不夹带别的字段。
    @ViewBuilder
    private func copyableRow(title: String, value: String) -> some View {
        Button {
            copyValue(value, key: "appid", label: "App ID")
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(LocalizedStringKey(title))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(width: 108, alignment: .leading)
                Text(value)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: copiedKey == "appid" ? "checkmark.circle.fill" : "doc.on.doc")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(copiedKey == "appid" ? Color.green : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if copiedKey == "appid" {
            Text("已复制，剪贴板里只有这一个值")
                .font(.caption2)
                .foregroundStyle(Color.green)
        }
    }

    private func copyValue(_ value: String, key: String, label: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "（读不到）", trimmed != "（未知）" else {
            copiedHint = Lang.isChinese
                ? "\(label)现在读不到，先点下面的「重新读取」。"
                : "\(label) is unavailable — tap \"Read again\" below."
            return
        }
        // 只写不读：iOS 27 上出问题的是「同步读剪贴板」。
        UIPasteboard.general.string = trimmed
        withAnimation(.easeOut(duration: 0.15)) {
            copiedKey = key
            copiedHint = Lang.isChinese
                ? "已复制 \(label)：\(trimmed)"
                : "Copied \(label): \(trimmed)"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            guard copiedKey == key else { return }
            withAnimation(.easeOut(duration: 0.2)) { copiedKey = "" }
        }
    }

    private func statusPill(match: Bool, wildcard: Bool) -> some View {
        let ok = match && !wildcard
        let text = wildcard ? "通配符 App ID —— SiriKit 不认"
            : (ok ? "两边一致" : "两边不一致")
        return HStack(spacing: 8) {
            Image(systemName: ok ? "equal.circle.fill" : "exclamationmark.circle.fill")
            Text(LocalizedStringKey(text)).font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(ok ? Color.green : Color.orange)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            Capsule().fill((ok ? Color.green : Color.orange).opacity(0.12))
        )
    }

    // MARK: - 能力

    private var abilityCard: some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                label("能力")
                abilityRow("Siri 能力", "com.apple.developer.siri",
                           value: snap.siri, detail: snap.siri ? "有" : "没有")
                abilityRow("MCM 身份", "com.apple.mobile.MobileHouseArrest",
                           value: snap.mcm, detail: snap.mcm ? "有" : "没有")
                if !snap.getTaskAllow.isEmpty {
                    metaRow("get-task-allow", snap.getTaskAllow)
                }
                if !snap.betaReports.isEmpty {
                    metaRow("beta-reports-active", snap.betaReports)
                }
                if !snap.aps.isEmpty {
                    metaRow("aps-environment", snap.aps)
                }
            }
        }
    }

    private func abilityRow(_ title: String, _ key: String,
                            value: Bool, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(title)).font(.subheadline.weight(.medium))
                Text(key)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Text(LocalizedStringKey(detail))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(value ? Color.green : Color.secondary)
        }
    }

    // MARK: - 全部权限（1.2）

    /// 折叠展示这次签名里的每一条 entitlement：收起只报数量，展开看全部。
    private var entitlementsCard: some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                label("签名证书权限")

                if entitlements.isEmpty {
                    Text("读不到 entitlements —— 这份签名可能残缺，或者签的时候只注入了最小集合。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    DisclosureGroup(isExpanded: $showEntitlements) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(entitlements.indices, id: \.self) { index in
                                entitlementRow(entitlements[index])
                            }

                            Button {
                                copyEntitlements()
                            } label: {
                                Label(copiedKey == "entitlements" ? "全部权限已复制" : "复制全部权限",
                                      systemImage: copiedKey == "entitlements"
                                        ? "checkmark.circle.fill" : "doc.on.doc")
                                    .font(.footnote.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(Color.accentColor.opacity(0.12))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 10)
                    } label: {
                        HStack(spacing: 8) {
                            Text(Lang.t("全部权限 \(entitlements.count) 项",
                                      "\(entitlements.count) entitlements"))
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Text(showEntitlements ? "收起" : "展开")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func entitlementRow(_ pair: (String, String)) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(pair.0)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text(pair.1)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func copyEntitlements() {
        guard !entitlements.isEmpty else { return }
        let text = entitlements.map { "\($0.0) = \($0.1)" }.joined(separator: "\n")
        UIPasteboard.general.string = text
        withAnimation(.easeOut(duration: 0.15)) {
            copiedKey = "entitlements"
            copiedHint = Lang.isChinese
                ? "已复制全部 \(entitlements.count) 项权限"
                : "Copied all \(entitlements.count) entitlements"
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            guard copiedKey == "entitlements" else { return }
            withAnimation(.easeOut(duration: 0.2)) { copiedKey = "" }
        }
    }

    // MARK: - 结论

    private var verdictCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                label("结论")
                Text(snap.verdict)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if !snap.hotd0gViable {
                    Text(snap.advice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder((snap.hotd0gViable ? Color.green : Color.orange).opacity(0.35),
                              lineWidth: 1)
        )
    }

    // MARK: - 操作

    private var actionRow: some View {
        VStack(spacing: 10) {
            Button {
                UIPasteboard.general.string = reportText
                copiedHint = Lang.t("已复制，直接粘贴发出去就行。",
                                    "Copied — just paste it.")
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.doc.fill")
                    Text("复制签名报告")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.accentColor)
                )
                .foregroundStyle(Color.white)
            }

            Button {
                copyValue(snap.appIDBundle.isEmpty ? "（读不到）" : snap.appIDBundle,
                          key: "appid", label: "App ID")
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: copiedKey == "appid" ? "checkmark.circle.fill" : "doc.on.doc")
                    Text(copiedKey == "appid" ? "App ID 已复制" : "复制 App ID")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                )
                .foregroundStyle(copiedKey == "appid" ? Color.green : Color.primary)
            }

            Button {
                snap = SigningProbe.snapshot()
                entitlements = SigningProbe.allEntitlements()
                copiedKey = ""
                copiedHint = ""
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise")
                    Text("重新读取")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                )
                .foregroundStyle(.primary)
            }

            if !copiedHint.isEmpty {
                Text(copiedHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var noteCard: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                label("怎么看")
                Text(Lang.t("同一份 IPA，用不同证书或不同工具签名，装到不同手机上，"
                     + "这里读到的「签名身份」可以完全不同 —— 因为它是签名那一刻写进包里的，"
                     + "跟 IPA 本身无关。",
                     "The same IPA, signed with a different certificate or tool and installed on "
                     + "another phone, can report a completely different signing identity — "
                     + "it is baked in at signing time, not in the IPA itself."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Lang.t("两台手机对比时，只要看「签名身份」和「App 包名」是不是对得上，"
                     + "以及 Siri 能力有没有。这两项决定壁纸那条 XPC 通不通。",
                     "When comparing two phones, only check whether the signing identity matches "
                     + "the bundle id and whether Siri is present. Those two decide whether the "
                     + "wallpaper XPC works."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 小组件

    private func label(_ text: String) -> some View {
        Text(LocalizedStringKey(text))
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.none)
    }

    private func metaRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(LocalizedStringKey(title))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(width: 108, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
    }

    // MARK: - 报告

    private var reportText: String {
        var lines: [String] = []
        lines.append("=== 签名报告 ===")
        lines.append("设备：\(systemLine)")
        lines.append("安装包：\(Self.appVersion)")
        lines.append("")
        lines.append("签名身份：\(snap.appID.isEmpty ? "(读不到)" : snap.appID)")
        lines.append("App 包名：\(snap.bundleID)")
        lines.append("签名 App ID：\(snap.appIDBundle)")
        lines.append("Team ID：\(snap.team)")
        lines.append("证书类型：\(snap.certKind)")
        lines.append("App ID 与包名一致：\(snap.match ? "是" : "否")")
        lines.append("通配符：\(snap.wildcard ? "是" : "否")")
        lines.append("siri=\(snap.siri ? 1 : 0) · MCM=\(snap.mcm ? 1 : 0)")
        if !snap.getTaskAllow.isEmpty { lines.append("get-task-allow=\(snap.getTaskAllow)") }
        if !snap.betaReports.isEmpty { lines.append("beta-reports-active=\(snap.betaReports)") }
        if !snap.aps.isEmpty { lines.append("aps-environment=\(snap.aps)") }
        if !snap.keychain.isEmpty { lines.append("keychain-access-groups=\(snap.keychain)") }
        lines.append("结论：\(snap.verdict)")
        if !snap.hotd0gViable { lines.append("建议：\(snap.advice)") }
        return lines.joined(separator: "\n")
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    // MARK: - 群聊

    /// 1.1：底部群聊入口。不跳出 App，直接在当前页面盖一层网页。
    private var chatCard: some View {
        Button {
            showChat = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.green.opacity(0.14))
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.green)
                }
                .frame(width: 38, height: 38)

                VStack(alignment: .leading, spacing: 3) {
                    Text("群聊")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("反馈签名问题 · 拿最新版")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 群聊网页（1.1）

struct ChatWebSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = true

    private static let chatURL = URL(string: "https://vellum.de5.net/chat")!

    var body: some View {
        NavigationView {
            ZStack {
                ChatWebView(url: Self.chatURL, isLoading: $isLoading)
                    .ignoresSafeArea(edges: .bottom)

                if isLoading {
                    ProgressView()
                        .controlSize(.large)
                }
            }
            .navigationTitle("群聊")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct ChatWebView: UIViewRepresentable {
    let url: URL
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.websiteDataStore = .default()

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let isLoading: Binding<Bool>

        init(isLoading: Binding<Bool>) {
            self.isLoading = isLoading
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading.wrappedValue = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading.wrappedValue = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading.wrappedValue = false
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            isLoading.wrappedValue = false
        }
    }
}
