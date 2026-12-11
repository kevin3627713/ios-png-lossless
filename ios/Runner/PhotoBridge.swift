import CoreLocation
import CryptoKit
import Flutter
import Photos
import UIKit
import UniformTypeIdentifiers

@MainActor
final class PhotoBridge {
    let channel: FlutterMethodChannel
    private weak var controller: UIViewController?
    private var phase = "idle"
    private var cancelled = false
    private var activeRead: PHAssetResourceDataRequestID?
    private var batch: PendingBatch?
    private var lastExports: [URL] = []
    private static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    init(controller: FlutterViewController) {
        self.controller = controller
        channel = FlutterMethodChannel(name: "png_lossless/photos", binaryMessenger: controller.binaryMessenger)
        channel.setMethodCallHandler { [weak self] call, reply in
            Task { @MainActor in
                guard let self else { reply(FlutterError(code: "unavailable", message: "照片服务不可用", details: nil)); return }
                await self.handle(call, reply)
            }
        }
    }

    func handle(_ call: FlutterMethodCall, _ reply: FlutterResult) async {
        let arguments = call.arguments as? [String: Any] ?? [:]
        do {
            switch call.method {
            case "scan":
                guard phase == "idle" else { throw Problem.busy }
                phase = "scan"
                defer { phase = "idle" }
                if arguments["request"] as? Bool == true,
                   PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                    _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                }
                let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                let items: [Item]
                if status == .authorized || status == .limited {
                    items = await Task.detached(priority: .userInitiated) { Self.scan() }.value
                } else { items = [] }
                reply(["authorization": Self.statusString(status), "items": items.map(\.wire)])
            case "run":
                guard phase == "idle" else { throw Problem.busy }
                let ids = arguments["ids"] as? [String] ?? []
                let preset = arguments["preset"] as? String ?? ""
                let mode = arguments["mode"] as? String ?? ""
                let network = arguments["network"] as? Bool ?? false
                guard !ids.isEmpty, Set(ids).count == ids.count, ["fast", "balanced", "max"].contains(preset),
                      ["files", "photos", "replace"].contains(mode) else { throw Problem.invalid }
                guard batch == nil else { throw Problem.pending }
                let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                guard status == .authorized || status == .limited else { throw Problem.permission }
                if mode == "replace", status != .authorized { throw Problem.fullPermission }
                phase = "run"; cancelled = false
                defer { phase = "idle" }
                reply(try await run(ids: ids, preset: preset, mode: mode, network: network))
            case "cancel":
                if phase == "run" || phase == "checking" {
                    cancelled = true
                    if let activeRead { PHAssetResourceManager.default().cancelDataRequest(activeRead) }
                }
                reply(nil)
            case "abandon":
                guard phase == "idle" else { throw Problem.busy }
                if batch?.token == arguments["token"] as? String { batch = nil }
                reply(nil)
            case "deleteVerified":
                guard phase == "idle" else { throw Problem.busy }
                guard let saved = batch, arguments["token"] as? String == saved.token,
                      arguments["personalLibraryConfirmed"] as? Bool == true else { throw Problem.pending }
                guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw Problem.fullPermission }
                phase = "checking"; cancelled = false
                defer { phase = "idle" }
                reply(try await deleteVerified(saved))
            case "export":
                guard phase == "idle", let controller, controller.presentedViewController == nil else { throw Problem.busy }
                guard !lastExports.isEmpty else { throw Problem.noExports }
                controller.present(UIDocumentPickerViewController(forExporting: lastExports, asCopy: true), animated: true)
                reply(nil)
            case "settings":
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
                reply(nil)
            default:
                reply(FlutterMethodNotImplemented)
            }
        } catch {
            reply(FlutterError(code: "photo_operation", message: (error as? Problem)?.description ?? error.localizedDescription, details: nil))
        }
    }

    private enum Problem: Error {
        case busy, pending, invalid, permission, fullPermission, noExports, cancelled
        case unavailable, tooLarge, notPNG, unsafeReplacement, unsupportedAlbum, failedVerification, changed
        var description: String {
            switch self {
            case .busy: return "另一项照片操作尚未完成。"
            case .pending: return "没有可用的确认批次，或上一个批次还未结束。"
            case .invalid: return "照片选择或压缩设置无效。"
            case .permission: return "请先允许读取照片。"
            case .fullPermission: return "替换需要完整照片访问权限，才能检查普通相册成员关系。"
            case .noExports: return "没有可导出的压缩版。"
            case .cancelled: return "已取消，未删除原图。"
            case .unavailable: return "无法读取原始文件；它可能只在 iCloud，或已移出可访问范围。"
            case .tooLarge: return "源文件超过 64 MiB 安全上限。"
            case .notPNG: return "原资源不是标准 PNG。"
            case .unsafeReplacement: return "这是编辑过、多资源、外部同步、共享、连拍、缺少拍摄时间或不支持删除的照片，原图不替换。"
            case .unsupportedAlbum: return "原图属于无法安全继承的普通或共享相册，原图不替换。"
            case .failedVerification: return "新照片未通过原文件/属性验证；原图保留。新照片可能已保存。"
            case .changed: return "原图或压缩版已变化、移除或无法复查，原图保留。"
            }
        }
    }

    private struct Item: Sendable {
        let id: String
        let name: String
        let date: Int64
        let replaceable: Bool
        var wire: [String: Any] { ["id": id, "name": name, "date": date, "replaceable": replaceable] }
    }

    private struct VerifiedPair {
        let sourceID: String
        let newID: String
        let originalHash: SHA256.Digest
        let newHash: SHA256.Digest
        let originalBytes: Int
        let newBytes: Int
        let modificationDate: Date?
        let newModificationDate: Date?
        let albumIDs: [String]
        let name: String
    }

    private struct PendingBatch {
        let token: String
        let pairs: [VerifiedPair]
        let network: Bool
    }

    private struct Report {
        var optimized = 0, unchanged = 0, failed = 0, saved = 0
        var originalBytes = 0, newBytes = 0
        var warnings: [String] = []
        mutating func warn(_ name: String, _ message: String) {
            if warnings.count < 20 { warnings.append("\(name)：\(message)") }
        }
        func wire(cancelled: Bool, pending: PendingBatch?) -> [String: Any] {
            var result: [String: Any] = ["optimized": optimized, "unchanged": unchanged, "failed": failed,
                "saved": saved, "savedBytes": originalBytes - newBytes, "warnings": warnings, "cancelled": cancelled,
                "ready": pending?.pairs.map(\.name) ?? []]
            if let pending { result["token"] = pending.token }
            return result
        }
    }

    private final class DataBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let limit = 64 * 1024 * 1024
        private var data = Data()
        private var exceeded = false
        func append(_ bytes: Data) {
            lock.lock(); defer { lock.unlock() }
            guard !exceeded else { return }
            if bytes.count > limit - data.count {
                exceeded = true; data = Data()
            } else { data.append(bytes) }
        }
        func finish() throws -> Data {
            lock.lock(); defer { lock.unlock() }
            if exceeded { throw Problem.tooLarge }
            return data
        }
    }

    private final class PlaceholderBox: @unchecked Sendable {
        private let lock = NSLock()
        private var id: String?
        func set(_ value: String) { lock.lock(); defer { lock.unlock() }; id = value }
        func get() -> String? { lock.lock(); defer { lock.unlock() }; return id }
    }

    private nonisolated static func statusString(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .limited: return "limited"
        case .notDetermined: return "notDetermined"
        case .denied, .restricted: return "unavailable"
        @unknown default: return "unavailable"
        }
    }

    private nonisolated static func pngResource(_ resources: [PHAssetResource]) -> PHAssetResource? {
        let originals = resources.filter { $0.type == .photo }
        guard originals.count == 1, let original = originals.first else { return nil }
        let name = original.originalFilename.lowercased()
        let type = UTType(original.uniformTypeIdentifier)
        return type?.conforms(to: .png) == true || name.hasSuffix(".png") ? original : nil
    }

    private nonisolated static func eligible(_ asset: PHAsset, resources: [PHAssetResource]) -> Bool {
        resources.count == 1 && resources[0].type == .photo && asset.sourceType == .typeUserLibrary
            && !asset.isHidden && asset.burstIdentifier == nil && !asset.mediaSubtypes.contains(.photoLive)
            && asset.creationDate != nil && asset.canPerform(.delete)
    }

    private nonisolated static func scan() -> [Item] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        var items: [Item] = []
        assets.enumerateObjects { asset, _, _ in
            autoreleasepool {
                let resources = PHAssetResource.assetResources(for: asset)
                guard let resource = pngResource(resources) else { return }
                let ms = asset.creationDate.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
                items.append(Item(id: asset.localIdentifier, name: resource.originalFilename,
                                  date: ms, replaceable: eligible(asset, resources: resources)))
            }
        }
        return items
    }

    private func fetch(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    private func read(_ resource: PHAssetResource, network: Bool) async throws -> Data {
        if cancelled { throw Problem.cancelled }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = network
        let buffer = DataBuffer()
        defer { activeRead = nil }
        let result: Data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            activeRead = PHAssetResourceManager.default().requestData(for: resource, options: options,
                dataReceivedHandler: { data in buffer.append(data) },
                completionHandler: { error in
                    if error != nil { continuation.resume(throwing: Problem.unavailable); return }
                    do { continuation.resume(returning: try buffer.finish()) }
                    catch { continuation.resume(throwing: error) }
                })
        }
        if cancelled { throw Problem.cancelled }
        return result
    }

    private func progress(_ label: String, _ done: Int, _ total: Int) {
        channel.invokeMethod("progress", arguments: ["label": label, "done": done, "total": total])
    }

    private func regularAlbums(_ asset: PHAsset) throws -> [PHAssetCollection] {
        let found = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        var albums: [PHAssetCollection] = []
        found.enumerateObjects { album, _, _ in albums.append(album) }
        guard albums.allSatisfy({ $0.assetCollectionSubtype == .albumRegular && $0.canPerform(.addContent) })
        else { throw Problem.unsupportedAlbum }
        return albums
    }

    private func run(ids: [String], preset: String, mode: String, network: Bool) async throws -> [String: Any] {
        let fm = FileManager.default
        let temporary = mode != "files"
        let folder: URL
        if temporary {
            folder = fm.temporaryDirectory.appendingPathComponent("PNG-\(UUID().uuidString)", isDirectory: true)
        } else {
            let docs = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            folder = docs.appendingPathComponent("PNG 压缩结果", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            lastExports = []
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { if temporary || (mode == "files" && lastExports.isEmpty) { try? fm.removeItem(at: folder) } }

        var report = Report()
        var ready: [VerifiedPair] = []
        for (index, id) in ids.enumerated() {
            if cancelled { break }
            progress("读取并压缩", index, ids.count)
            var name = "第 \(index + 1) 项"
            do {
                guard let original = fetch(id) else { throw Problem.unavailable }
                let resources = PHAssetResource.assetResources(for: original)
                guard let source = Self.pngResource(resources) else { throw Problem.notPNG }
                name = source.originalFilename
                var albums: [PHAssetCollection] = []
                if mode == "replace" {
                    guard Self.eligible(original, resources: resources) else { throw Problem.unsafeReplacement }
                    albums = try regularAlbums(original)
                } else if mode == "photos", PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized {
                    do { albums = try regularAlbums(original) }
                    catch { report.warn(name, "部分相册不可编辑，复制品可能不在原有相册中。") }
                }
                let data = try await read(source, network: network)
                guard data.starts(with: Self.signature) else { throw Problem.notPNG }

                let optimization = try await Task.detached(priority: .userInitiated) {
                    try PNGOptimizer.optimizeWithStatus(data, preset: preset)
                }.value
                if cancelled { break }
                let compact = optimization.data
                guard compact.count < data.count else {
                    report.unchanged += 1
                    if let reason = optimization.skipReason { report.warn(name, reason) }
                    continue
                }
                let originalFilename = safeFilename(name)
                let destination = folder.appendingPathComponent(mode == "files" ? "\(index + 1)-\(originalFilename)" : "\(index + 1).png")
                try compact.write(to: destination, options: .atomic)
                report.optimized += 1
                report.originalBytes += data.count
                report.newBytes += compact.count
                if mode == "files" { lastExports.append(destination); report.saved += 1; continue }

                let outputID = try await save(destination, filename: name, original: original, albums: albums)
                report.saved += 1
                try? fm.removeItem(at: destination)
                if cancelled { break }
                // PhotoKit may regenerate the resource. Only a readback of the original new resource is authoritative.
                guard let copy = fetch(outputID),
                      let resource = Self.pngResource(PHAssetResource.assetResources(for: copy)),
                      try await read(resource, network: false) == compact
                else { throw Problem.failedVerification }
                if !attributesMatch(copy, original) {
                    if mode == "replace" { throw Problem.failedVerification }
                    report.warn(name, "照片未继承所有可写属性；原图保留。")
                }
                if resource.originalFilename != name {
                    report.warn(name, "iOS 保存时更改了文件名。")
                }
                if mode == "replace" {
                    let albumIDs = albums.map(\.localIdentifier).sorted()
                    guard Self.eligible(copy, resources: PHAssetResource.assetResources(for: copy)),
                          (try regularAlbums(copy)).map(\.localIdentifier).sorted() == albumIDs else {
                        throw Problem.failedVerification
                    }
                    ready.append(VerifiedPair(sourceID: id, newID: outputID,
                        originalHash: SHA256.hash(data: data), newHash: SHA256.hash(data: compact),
                        originalBytes: data.count, newBytes: compact.count, modificationDate: original.modificationDate,
                        newModificationDate: copy.modificationDate, albumIDs: albumIDs, name: name))
                }
            } catch {
                if cancelled { break }
                report.failed += 1
                let reason = (error as? Problem)?.description ?? "读取、压缩或保存失败；未删除原图。"
                report.warn(name, reason)
            }
        }
        progress(cancelled ? "已取消" : "已完成", cancelled ? 0 : ids.count, ids.count)
        if !cancelled, !ready.isEmpty {
            batch = PendingBatch(token: UUID().uuidString, pairs: ready, network: network)
        }
        return report.wire(cancelled: cancelled, pending: batch)
    }

    private func safeFilename(_ raw: String) -> String {
        let basename = (raw as NSString).lastPathComponent
        let clean = basename.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != ":" && $0 != "/" }
        var base = String(String.UnicodeScalarView(clean))
        if base.lowercased().hasSuffix(".png") { base = String(base.dropLast(4)) }
        let trimmed = String(base.prefix(45)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty ? "image" : trimmed) + ".png"
    }

    private func save(_ url: URL, filename: String, original: PHAsset, albums: [PHAssetCollection]) async throws -> String {
        let box = PlaceholderBox()
        let date = original.creationDate
        let location = original.location
        let favorite = original.isFavorite
        try await PHPhotoLibrary.shared().performChanges {
            let creation = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            options.uniformTypeIdentifier = UTType.png.identifier
            options.shouldMoveFile = false
            creation.addResource(with: .photo, fileURL: url, options: options)
            if let date { creation.creationDate = date }
            creation.location = location
            creation.isFavorite = favorite
            guard let placeholder = creation.placeholderForCreatedAsset else { return }
            box.set(placeholder.localIdentifier)
            for album in albums {
                PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
            }
        }
        guard let id = box.get() else { throw Problem.failedVerification }
        return id
    }

    private func attributesMatch(_ a: PHAsset, _ b: PHAsset) -> Bool {
        guard a.isFavorite == b.isFavorite, a.isHidden == b.isHidden,
              a.pixelWidth == b.pixelWidth, a.pixelHeight == b.pixelHeight else { return false }
        switch (a.creationDate, b.creationDate) {
        case (nil, nil): break
        case let (x?, y?) where abs(x.timeIntervalSince(y)) < 0.01: break
        default: return false
        }
        switch (a.location, b.location) {
        case (nil, nil): return true
        case let (x?, y?):
            return x.distance(from: y) < 0.1 && abs(x.altitude - y.altitude) < 0.1
        default: return false
        }
    }

    private func deleteVerified(_ saved: PendingBatch) async throws -> [String: Any] {
        var candidates: [PHAsset] = []
        var skipped: [String] = []
        let protected = Set(saved.pairs.map(\.newID))
        for (index, pair) in saved.pairs.enumerated() {
            if cancelled { throw Problem.cancelled }
            progress("删除前重新校验", index, saved.pairs.count)
            do {
                guard !protected.contains(pair.sourceID),
                      let original = fetch(pair.sourceID), let copy = fetch(pair.newID) else { throw Problem.changed }
                let originalResources = PHAssetResource.assetResources(for: original)
                guard let source = Self.pngResource(originalResources),
                      let destination = Self.pngResource(PHAssetResource.assetResources(for: copy)),
                      Self.eligible(original, resources: originalResources),
                      Self.eligible(copy, resources: PHAssetResource.assetResources(for: copy)),
                      original.modificationDate == pair.modificationDate, copy.modificationDate == pair.newModificationDate,
                      attributesMatch(original, copy),
                      (try regularAlbums(original)).map(\.localIdentifier).sorted() == pair.albumIDs,
                      (try regularAlbums(copy)).map(\.localIdentifier).sorted() == pair.albumIDs
                else { throw Problem.changed }
                let originalData = try await read(source, network: saved.network)
                guard originalData.count == pair.originalBytes, SHA256.hash(data: originalData) == pair.originalHash
                else { throw Problem.changed }
                let newData = try await read(destination, network: saved.network)
                guard newData.count == pair.newBytes, newData.count < originalData.count,
                      SHA256.hash(data: newData) == pair.newHash else { throw Problem.changed }
                candidates.append(original)
            } catch {
                if cancelled { throw Problem.cancelled }
                if skipped.count < 20 { skipped.append(pair.name + "：原图或压缩版有变化，或无法重新验证，已保留原图。") }
            }
        }
        if cancelled { throw Problem.cancelled }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw Problem.fullPermission }

        // Repeat the metadata snapshot just before the transaction after all byte reads finish.
        let pairsBySource = Dictionary(uniqueKeysWithValues: saved.pairs.map { ($0.sourceID, $0) })
        let sources: [PHAsset] = candidates.compactMap { candidate in
            guard let pair = pairsBySource[candidate.localIdentifier],
                  let original = fetch(pair.sourceID), let copy = fetch(pair.newID),
                  original.modificationDate == pair.modificationDate, copy.modificationDate == pair.newModificationDate,
                  attributesMatch(original, copy),
                  Self.eligible(original, resources: PHAssetResource.assetResources(for: original)),
                  Self.eligible(copy, resources: PHAssetResource.assetResources(for: copy)),
                  (try? regularAlbums(original).map(\.localIdentifier).sorted()) == pair.albumIDs,
                  (try? regularAlbums(copy).map(\.localIdentifier).sorted()) == pair.albumIDs
            else { return nil }
            return original
        }
        guard !sources.isEmpty else {
            batch = nil
            return ["deleted": 0, "skipped": saved.pairs.count, "warnings": skipped]
        }
        phase = "deleting"
        progress("等待系统确认删除", 0, sources.count)
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(sources as NSArray) }
        batch = nil
        var deleted = 0
        for original in sources where fetch(original.localIdentifier) == nil { deleted += 1 }
        return ["deleted": deleted, "skipped": saved.pairs.count - deleted, "warnings": skipped]
    }
}
