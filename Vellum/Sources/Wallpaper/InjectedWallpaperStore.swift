//
//  InjectedWallpaperStore.swift
//  Vellum
//
//  「重置收藏」的数据层。
//
//  它**不查 App 自己的账本**，而是直接扫 PosterBoard 壁纸库 —— 这样别人（别的
//  注入工具、或本 App 的旧版本）写进去的壁纸也能被列出来、被删掉。
//
//  ## 判据
//  一条记录算「注入型壁纸条目」，当且仅当下面三条同时成立：
//
//  1. `versions/<n>/contents/` 下有 `*.wallpaper` 目录，且里面有 `Wallpaper.plist`
//     —— 照片壁纸（PhotosPosterProvider）没有这个包，天然被排除；
//  2. 整个条目里**没有** `com.apple.posterkit.provider.contents.galleryOptions`
//     —— 那是系统画廊卡的标志（CollectionsPoster 的 4 张 Apple 卡全都有）；
//  3. 壁纸包里**没有** `Info.plist` / `*.lproj`
//     —— 只有 Apple 自带的多语言画廊资源才带这些。
//
//  2026-10-28 用真机导出快照核对过：148 个 `*.wallpaper` 包里 144 个判为注入
//  （2 个 descriptors + 140 个 configurations + 2 个 fix24 误写进 MercuryPoster 的），
//  4 个判为系统卡（Stripe_Green / Multicolored / iOS_17 / Clownfish），与人工核对一致。
//
//  ## 归组
//  同一张壁纸被点选多次会在 `configurations/` 里留下多个 UUID 目录。
//  这里按 `family + name`（`Wallpaper.plist` 的两个字段）归成一行，
//  删一行 = 删掉这张壁纸的全部实例。
//

import Foundation

// MARK: - Model

struct InjectedWallpaper: Identifiable, Equatable {
    /// 一个落盘条目（= 一个 UUID 目录）。
    struct Entry: Equatable {
        let generation: Int
        let provider: String
        let bucket: String
        let uuid: String
        let bundleName: String
        let identifier: Int?
    }

    let id: String
    let name: String
    let family: String?
    let wantsDeviceMotion: Bool
    let entries: [Entry]

    var instanceCount: Int { entries.count }

    /// 写进这张壁纸的扩展（去重、排序）。
    var providers: [String] { Array(Set(entries.map { $0.provider })).sorted() }

    /// 有没有条目落在本 App 的默认落点之外 —— 也就是别的工具（或旧版本）注入的。
    var hasForeignProvider: Bool {
        providers.contains { $0 != DirectWallpaperStore.userWallpaperExtension }
    }

    /// `family` 有时是一整段制作说明（几十个字符），太长就不显示。
    var readableFamily: String? {
        guard let family, !family.isEmpty, family.count <= 32 else { return nil }
        return family
    }

    var subtitle: String {
        var parts: [String] = []
        if let readableFamily { parts.append(readableFamily) }
        parts.append("\(instanceCount) 个条目")
        if hasForeignProvider { parts.append("其他扩展") }
        return parts.joined(separator: " · ")
    }

    var providerSummary: String {
        providers.map(InjectedWallpaperStore.shortProviderName).joined(separator: " / ")
    }
}

// MARK: - Store

enum InjectedWallpaperStore {
    /// 要扫的桶。
    /// `descriptors` = 合集里的画廊卡；`configurations` = 用户点选后系统生成的实例；
    /// `staticdescriptors` / `suggestionDescriptors` 目前为空，但别的工具可能往里写，一并扫。
    static let scannedBuckets = [
        "descriptors",
        "configurations",
        "staticdescriptors",
        "suggestionDescriptors",
    ]

    struct ScanReport {
        var items: [InjectedWallpaper] = []
        /// 扫过多少个条目目录（含系统卡）。
        var scannedEntries = 0
        /// 其中判定为系统自带卡的数量（界面上用来安抚用户：这些没被删）。
        var systemCardCount = 0
        var generations: [Int] = []
        /// 没拿到壁纸库访问权限。
        var accessDenied = false
        /// 连容器路径都不知道（没导入过、也没连过隧道）。
        var containerMissing = false

        var injectedEntryCount: Int {
            items.reduce(0) { $0 + $1.instanceCount }
        }
    }

    struct RemovalReport {
        var removedEntries = 0
        var failedEntries = 0
        var removedWallpapers = 0
        /// 删掉的 UUID 目录名，用来同步清理 App 自己的账本。
        var removedUUIDs: Set<String> = []
    }

    // MARK: Scan

    static func scan(containerPath: String) -> ScanReport {
        var report = ScanReport()
        let fm = FileManager.default

        var container = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if container.isEmpty {
            // 缓存里没有就现场找一个可写的（这一步顺带拿到沙盒扩展）。
            container = DirectWallpaperStore.firstWritableContainer(preferred: []) ?? ""
        }
        guard !container.isEmpty else {
            report.containerMissing = true
            return report
        }

        let store = DirectWallpaperStore.storeURL(containerPath: container)
        guard DirectWallpaperStore.grantAccess(to: store.path)
            || DirectWallpaperStore.grantAccess(to: container) else {
            report.accessDenied = true
            return report
        }

        let generations = generationNumbers(in: store)
        report.generations = generations

        // key = "family|name"，value = 归组中的条目
        var groups: [String: (meta: WallpaperMeta, entries: [InjectedWallpaper.Entry])] = [:]

        for generation in generations {
            let extRoot = store.appendingPathComponent("\(generation)/Extensions", isDirectory: true)
            guard let providers = try? fm.contentsOfDirectory(
                at: extRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { continue }

            for providerURL in providers {
                let provider = providerURL.lastPathComponent
                for bucket in scannedBuckets {
                    let bucketURL = providerURL.appendingPathComponent(bucket, isDirectory: true)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: bucketURL.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    guard let entryURLs = try? fm.contentsOfDirectory(
                        at: bucketURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
                    ) else { continue }

                    for entryURL in entryURLs {
                        var entryIsDir: ObjCBool = false
                        guard fm.fileExists(atPath: entryURL.path, isDirectory: &entryIsDir),
                              entryIsDir.boolValue else { continue }

                        report.scannedEntries += 1
                        switch classify(entryURL) {
                        case .blank:
                            break
                        case .systemCard:
                            report.systemCardCount += 1
                        case .injected(let meta, let bundleName):
                            let entry = InjectedWallpaper.Entry(
                                generation: generation,
                                provider: provider,
                                bucket: bucket,
                                uuid: entryURL.lastPathComponent,
                                bundleName: bundleName,
                                identifier: meta.identifier
                            )
                            let key = "\(meta.family ?? "")|\(meta.name)"
                            if var existing = groups[key] {
                                // 同一个 UUID 在多个版本目录里只会被扫到一次；
                                // 这里再兜一层，避免版本目录重复枚举导致重复计数。
                                if !existing.entries.contains(where: { $0.uuid == entry.uuid && $0.bucket == entry.bucket }) {
                                    existing.entries.append(entry)
                                }
                                groups[key] = existing
                            } else {
                                groups[key] = (meta: meta, entries: [entry])
                            }
                        }
                    }
                }
            }
        }

        report.items = groups.values.map { group in
            InjectedWallpaper(
                id: "\(group.meta.family ?? "")|\(group.meta.name)",
                name: group.meta.name,
                family: group.meta.family,
                wantsDeviceMotion: group.meta.wantsMotion,
                entries: group.entries.sorted { lhs, rhs in
                    if lhs.provider != rhs.provider { return lhs.provider < rhs.provider }
                    if lhs.bucket != rhs.bucket { return lhs.bucket < rhs.bucket }
                    return lhs.uuid < rhs.uuid
                }
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        return report
    }

    // MARK: Remove

    static func remove(
        _ items: [InjectedWallpaper],
        containerPath: String,
        log: (String) -> Void = { _ in }
    ) -> RemovalReport {
        var report = RemovalReport()
        let fm = FileManager.default

        var container = containerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if container.isEmpty {
            container = DirectWallpaperStore.firstWritableContainer(preferred: []) ?? ""
        }
        guard !container.isEmpty else {
            log("没有可写的壁纸库容器")
            return report
        }
        let store = DirectWallpaperStore.storeURL(containerPath: container)

        for item in items {
            var removedForItem = 0
            for entry in item.entries {
                let directory = store
                    .appendingPathComponent("\(entry.generation)/Extensions/\(entry.provider)/\(entry.bucket)", isDirectory: true)
                    .appendingPathComponent(entry.uuid, isDirectory: true)

                guard fm.fileExists(atPath: directory.path) else {
                    // 已经不在了 —— 不算失败，按已清理处理。
                    report.removedUUIDs.insert(entry.uuid)
                    removedForItem += 1
                    continue
                }

                let parent = directory.deletingLastPathComponent()
                if !DirectWallpaperStore.grantAccess(to: parent.path),
                   !DirectWallpaperStore.grantAccess(to: container) {
                    report.failedEntries += 1
                    log("✗ 拿不到权限：\(entry.provider)/\(entry.bucket)/\(entry.uuid)")
                    continue
                }

                do {
                    try fm.removeItem(at: directory)
                    report.removedEntries += 1
                    report.removedUUIDs.insert(entry.uuid)
                    removedForItem += 1
                } catch {
                    if fm.fileExists(atPath: directory.path) {
                        report.failedEntries += 1
                        log("✗ 删除失败 \(entry.uuid)：\(error.localizedDescription)")
                    } else {
                        report.removedEntries += 1
                        report.removedUUIDs.insert(entry.uuid)
                        removedForItem += 1
                    }
                }
            }
            if removedForItem > 0 { report.removedWallpapers += 1 }
        }

        log("删除完成：\(report.removedEntries) 个条目 / 失败 \(report.failedEntries) 个")
        return report
    }

    // MARK: Naming

    static func shortProviderName(_ identifier: String) -> String {
        switch identifier {
        case "com.apple.WallpaperKit.CollectionsPoster":
            return "收藏"
        case "com.apple.MercuryPoster":
            return "Mercury"
        case "com.apple.PhotosUIPrivate.PhotosPosterProvider":
            return "照片"
        case "com.apple.PhotosUIPrivate.PhotosAmbientPosterProvider":
            return "照片环境"
        default:
            return identifier.split(separator: ".").last.map(String.init) ?? identifier
        }
    }

    // MARK: Internals

    private struct WallpaperMeta {
        let name: String
        let family: String?
        let identifier: Int?
        let wantsMotion: Bool
    }

    private enum EntryVerdict {
        case blank
        case systemCard
        case injected(WallpaperMeta, String)
    }

    private static func generationNumbers(in store: URL) -> [Int] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: store, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        var result: [Int] = []
        for url in entries {
            guard let value = Int(url.lastPathComponent) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(
                atPath: url.appendingPathComponent("Extensions").path, isDirectory: &isDir
            ), isDir.boolValue else { continue }
            result.append(value)
        }
        return result.sorted()
    }

    private static func classify(_ entryURL: URL) -> EntryVerdict {
        let fm = FileManager.default
        let versionsURL = entryURL.appendingPathComponent("versions", isDirectory: true)
        guard let versions = try? fm.contentsOfDirectory(
            at: versionsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ), !versions.isEmpty else { return .blank }

        var found: (WallpaperMeta, String)?
        var sawGalleryOptions = false
        var sawLocalized = false

        for versionURL in versions {
            let contentsURL = versionURL.appendingPathComponent("contents", isDirectory: true)
            guard let contents = try? fm.contentsOfDirectory(
                at: contentsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }

            // fix153：先把真正的 `*.wallpaper` 目录收集出来。
            // 标准包在 contents 一级；集合包（iPhone Duo 那类）多套一层
            // `<name>.wallpaperCollection/Wallpapers/`，不穿透就会读成 .blank。
            var wallpaperDirs: [URL] = []
            for item in contents {
                let itemName = item.lastPathComponent
                if itemName == "com.apple.posterkit.provider.contents.galleryOptions" {
                    sawGalleryOptions = true
                    continue
                }
                if itemName.hasSuffix(".wallpaper") {
                    wallpaperDirs.append(item)
                } else if itemName.hasSuffix(".wallpaperCollection") {
                    let collectionInner = item.appendingPathComponent("Wallpapers", isDirectory: true)
                    if let subs = try? fm.contentsOfDirectory(
                        at: collectionInner, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                    ) {
                        wallpaperDirs.append(contentsOf: subs.filter {
                            $0.lastPathComponent.hasSuffix(".wallpaper")
                        })
                    }
                }
            }

            for item in wallpaperDirs {
                let itemName = item.lastPathComponent

                let inner = (try? fm.contentsOfDirectory(atPath: item.path)) ?? []
                if inner.contains("Info.plist") || inner.contains(where: { $0.hasSuffix(".lproj") }) {
                    sawLocalized = true
                    continue
                }
                if found != nil { continue }

                guard let plist = readPlist(item.appendingPathComponent("Wallpaper.plist")) else { continue }
                let fallbackName = itemName.hasSuffix(".wallpaper")
                    ? String(itemName.dropLast(".wallpaper".count))
                    : itemName
                let meta = WallpaperMeta(
                    name: (plist["name"] as? String) ?? fallbackName,
                    family: plist["family"] as? String,
                    identifier: (plist["identifier"] as? NSNumber)?.intValue,
                    wantsMotion: (plist["wantsDeviceMotion"] as? Bool) ?? false
                )
                found = (meta, itemName)
            }
        }

        if sawGalleryOptions || sawLocalized { return .systemCard }
        guard let found else { return .blank }
        return .injected(found.0, found.1)
    }

    private static func readPlist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let object = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) else { return nil }
        return object as? [String: Any]
    }
}
