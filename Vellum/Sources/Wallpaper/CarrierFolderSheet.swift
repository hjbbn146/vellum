import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// ★ build281（老板 2026-12-13）：壁纸载体文件夹。
///
/// 以前这个入口埋在「更多设置 › 壁纸通道」里，每次装完都要钻进去手选一次，
/// 老板原话是「你藏得太深了，好麻烦」。现在三条路：
///   ① 装机第一次启动 / 第一次导入 → 自动用 App 自己的 Documents
///      （=「文件 › 我的 iPhone › Vellum」），用户完全看不到这一步；
///   ② 自动不成（极少见：目录没被文件 App 收录）→ 导入前这个弹窗自己弹出来，
///      选完立刻接着导入，不用回设置页；
///   ③ 壁纸页右上角「⋯ › 壁纸载体文件夹」手动管理（换一个 / 清除）。
///
/// 为什么一定要「载体」：hotd0g 伪造的 `fp:` item 是相对载体算的，
/// 没有载体就算连上 siriactionsd，每次穿越也会落到不存在的路径上。
struct CarrierFolderSheet: View {
    /// true = 导入闸门（有「取消导入」，选完自动继续导入）；
    /// false = 从「⋯」菜单进来，纯管理。
    var gateMode: Bool = false
    var onFinish: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var note = ""

    private var currentPath: String { Hotd0g.carrierPath }
    private var usingVellumFolder: Bool { currentPath.hasSuffix("/Documents") }

    var body: some View {
        VellumNavRoot {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    whyCard
                    actionCard
                    if !note.isEmpty {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if Hotd0g.hasCarrier { currentCard }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .navigationTitle(gateMode ? "先准备载体" : "壁纸载体")
            .compatInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(gateMode ? "取消导入" : "关闭") {
                        if gateMode { onFinish(false) } else { dismiss() }
                    }
                }
            }
        }
        .fileImporter(isPresented: $showPicker,
                      allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                if Hotd0g.setCarrierFolder(url) {
                    note = "已设为载体：\(url.path)"
                    DiagLog.append("carrier-sheet: 手选载体 \(url.path)")
                    onFinish(true)
                } else {
                    note = "这个文件夹存不下来，换一个再试（建议选「我的 iPhone」下的文件夹）。"
                }
            case .failure(let error):
                note = "选择失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 组件

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.title3)
                    .foregroundStyle(.blue)
                Text(gateMode ? "还差一个载体文件夹" : "载体文件夹")
                    .font(.title3.bold())
            }
            Text(gateMode
                 ? "壁纸写入需要一个「起点文件夹」，自动创建没成功，这里选一个就行 —— 选完会立刻接着导入。"
                 : "载体决定壁纸写入路径的起点。正常情况下会自动建好，不需要你管。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var whyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("1", "载体只是「起点」，里面的文件不会被读取、也不会被改动。")
            row("2", "默认用 App 自己的文件夹（「文件 › 我的 iPhone › Vellum」），一次设好永久记住。")
            row("3", "手动选的话，进「我的 iPhone」后直接选那一层的文件夹，不要选它里面的子文件夹。")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func row(_ index: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(index)
                .font(.caption2.bold())
                .foregroundStyle(.white)
                .frame(width: 16, height: 16)
                .background(Color.blue)
                .clipShape(Circle())
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actionCard: some View {
        VStack(spacing: 10) {
            Button {
                let ok = Hotd0g.autoCarrierIfNeeded()
                if ok {
                    note = "已使用 Vellum 文件夹：\(Hotd0g.carrierPath)"
                    DiagLog.append("carrier-sheet: 自动载体成功 \(Hotd0g.carrierPath)")
                    onFinish(true)
                } else if Hotd0g.hasCarrier {
                    note = "当前已经在用：\(Hotd0g.carrierPath)"
                } else {
                    note = "自动创建没成功，改用下面的手动选择。"
                }
            } label: {
                Label(usingVellumFolder ? "已经在用 Vellum 文件夹" : "自动使用 Vellum 文件夹",
                      systemImage: "wand.and.stars")
                    .frame(maxWidth: .infinity)
            }
            .glassProminentButton()
            .disabled(usingVellumFolder && Hotd0g.hasCarrier)

            Button {
                showPicker = true
            } label: {
                Label(Hotd0g.hasCarrier ? "换一个文件夹（从文件选）" : "从文件里选一个文件夹",
                      systemImage: "folder")
                    .frame(maxWidth: .infinity)
            }
            .glassButton()
        }
        .controlSize(.large)
    }

    private var currentCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前载体")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            Text(currentPath.isEmpty ? "未设置" : currentPath)
                .font(.caption.monospaced())
                .fixedSize(horizontal: false, vertical: true)
            Button(role: .destructive) {
                Hotd0g.clearCarrierFolder()
                note = "已清除。下次导入会自动重新建一个。"
            } label: {
                Label("清除载体", systemImage: "trash")
            }
            .font(.caption)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
