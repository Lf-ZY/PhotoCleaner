import ImageIO
import UIKit
import SwiftUI
import Photos
import PhotosUI
import Vision
import CryptoKit
import AVKit

struct Item: Identifiable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
    var estimate: Int64 {
        if asset.mediaType == .video { return Int64(asset.duration * Double(asset.pixelWidth) * Double(asset.pixelHeight) * 0.65 / 8) }
        return Int64(asset.pixelWidth) * Int64(asset.pixelHeight) / 2
    }
}
enum Category: String, CaseIterable, Identifiable {
    case screenshots = "截图", duplicates = "重复照片", similar = "相似照片", videos = "视频", large = "大文件", all = "全部资源"
    var id: String { rawValue }
    var icon: String { switch self { case .screenshots: return "camera.viewfinder"; case .duplicates: return "square.on.square"; case .similar: return "photo.on.rectangle.angled"; case .videos: return "video"; case .large: return "externaldrive"; case .all: return "photo.stack" } }
}
struct PhotoGroup: Identifiable { let id = UUID(); var items: [Item] }
final class Images {
    static let shared = Images()
    let manager = PHCachingImageManager()
    let cache = NSCache<NSString, UIImage>()
    init() { cache.totalCostLimit = 40 * 1024 * 1024 }
    func clear() { cache.removeAllObjects(); manager.stopCachingImagesForAllAssets() }
    func image(_ item: Item, size: Int, network: Bool = false, fit: Bool = false) async -> UIImage? {
        let key = "\(item.id)-\(size)-\(fit)" as NSString
        if let value = cache.object(forKey: key) { return value }
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions(); options.deliveryMode = .highQualityFormat; options.resizeMode = .fast; options.isNetworkAccessAllowed = network
            manager.requestImage(for: item.asset, targetSize: CGSize(width: size, height: size), contentMode: fit ? .aspectFit : .aspectFill, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                if let image = image { self.cache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4)) }
                continuation.resume(returning: image)
            }
        }
    }
}
actor Scanner {
    func fingerprint(_ item: Item) async -> String? {
        let resources = PHAssetResource.assetResources(for: item.asset)
        guard resources.count == 1, let resource = resources.first, resource.type == .photo else { return nil }
        return await withCheckedContinuation { c in
            let options = PHAssetResourceRequestOptions(); options.isNetworkAccessAllowed = false
            var hash = SHA256(); var bytes = 0
            PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: { data in hash.update(data: data); bytes += data.count }, completionHandler: { error in
                c.resume(returning: error == nil && bytes > 0 ? "\(bytes):" + hash.finalize().map { String(format: "%02x", $0) }.joined() : nil)
            })
        }
    }
    func feature(_ item: Item) async -> VNFeaturePrintObservation? {
        guard !Task.isCancelled, let image = await Images.shared.image(item, size: 384, fit: true), let cg = image.cgImage else { return nil }
        let request = VNGenerateImageFeaturePrintRequest(); request.revision = VNGenerateImageFeaturePrintRequestRevision1
        let orientation: CGImagePropertyOrientation
        switch image.imageOrientation { case .up: orientation = .up; case .down: orientation = .down; case .left: orientation = .left; case .right: orientation = .right; case .upMirrored: orientation = .upMirrored; case .downMirrored: orientation = .downMirrored; case .leftMirrored: orientation = .leftMirrored; case .rightMirrored: orientation = .rightMirrored; @unknown default: orientation = .up }
        do { try VNImageRequestHandler(cgImage: cg, orientation: orientation).perform([request]); return request.results?.first as? VNFeaturePrintObservation } catch { return nil }
    }
    func matches(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Bool { var d: Float = 0; do { try a.computeDistance(&d, to: b); return d < 10 } catch { return false } }
}
@MainActor final class Library: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published var permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var items: [Item] = []
    @Published var duplicates: [PhotoGroup] = []
    @Published var similar: [PhotoGroup] = []
    @Published var selected = Set<String>()
    @Published var progress = ""
    @Published var notice = ""
    @Published var busy = false
    @Published var deleting = false
    private var job: Task<Void, Never>?
    private var generation = UUID()
    private let scanner = Scanner()
    override init() { super.init(); PHPhotoLibrary.shared().register(self) }
    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) { Task { @MainActor [weak self] in self?.reload() } }
    func authorize() async { permission = await PHPhotoLibrary.requestAuthorization(for: .readWrite); reload() }
    func reload() {
        stop(); permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        duplicates = []; similar = []; Images.shared.clear()
        guard permission == .authorized || permission == .limited else { items = []; selected = []; return }
        let options = PHFetchOptions(); options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result: PHFetchResult<PHAsset> = PHAsset.fetchAssets(with: options)
        var new: [Item] = []; result.enumerateObjects { asset, _, _ in new.append(Item(asset: asset)) }
        items = new; selected.formIntersection(Set(new.map(\.id)))
    }
    func groups(_ c: Category) -> [PhotoGroup] {
        switch c { case .duplicates: return duplicates; case .similar: return similar; default: return [] }
    }
    func list(_ c: Category) -> [Item] {
        switch c {
        case .screenshots: return items.filter { $0.asset.mediaSubtypes.contains(.photoScreenshot) }
        case .videos: return items.filter { $0.asset.mediaType == .video }.sorted { $0.estimate > $1.estimate }
        case .large: return items.filter { $0.estimate >= 20_000_000 }.sorted { $0.estimate > $1.estimate }
        case .duplicates, .similar: return groups(c).flatMap(\.items)
        case .all: return items
        }
    }
    func toggle(_ item: Item) { if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) } }
    func stop() { job?.cancel(); job = nil; generation = UUID(); busy = false; progress = "" }
    func scan(_ category: Category) {
        guard !busy, !deleting else { return }; busy = true; let token = UUID(); generation = token
        let photos = items.filter { $0.asset.mediaType == .image && !$0.asset.mediaSubtypes.contains(.photoLive) }
        let scanner = self.scanner
        job = Task {
            var skipped = 0
            if category == .duplicates {
                duplicates = []
                let candidates = Dictionary(grouping: photos) { "\($0.asset.pixelWidth)x\($0.asset.pixelHeight)" }.values.filter { $0.count > 1 }.flatMap { $0 }
                var hashes: [String: [Item]] = [:]
                for (i, item) in candidates.enumerated() {
                    guard !Task.isCancelled, generation == token else { return }
                    progress = "重复检测 \(i+1)/\(candidates.count)"
                    if let h = await scanner.fingerprint(item) { hashes[h, default: []].append(item) } else { skipped += 1 }
                    if i % 20 == 0 { await Task.yield() }
                }
                guard generation == token else { return }
                duplicates = hashes.values.filter { $0.count > 1 }.map { PhotoGroup(items: $0.sorted { ($0.asset.creationDate ?? .distantPast) < ($1.asset.creationDate ?? .distantPast) }) }.sorted { $0.items[0].id < $1.items[0].id }
            } else {
                similar = []
                var recent: [(Item, VNFeaturePrintObservation)] = []; var groups: [PhotoGroup] = []; var membership: [String: Int] = [:]
                let candidates = photos.filter { !$0.asset.mediaSubtypes.contains(.photoScreenshot) && $0.asset.creationDate != nil }
                for (i, item) in candidates.enumerated() {
                    guard !Task.isCancelled, generation == token else { return }
                    progress = "相似检测 \(i+1)/\(candidates.count)"
                    if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { notice = "设备温度较高，已停止扫描，请稍后重试。"; stop(); return }
                    guard let feature = await scanner.feature(item) else { skipped += 1; continue }
                    recent = recent.filter { abs($0.0.asset.creationDate!.timeIntervalSince(item.asset.creationDate!)) <= 3600 }
                    for (previous, previousFeature) in recent.reversed() {
                        if await scanner.matches(feature, previousFeature) {
                            if let index = membership[previous.id] { groups[index].items.append(item); membership[item.id] = index }
                            else { let index = groups.count; groups.append(PhotoGroup(items: [previous, item])); membership[previous.id] = index; membership[item.id] = index }
                            break
                        }
                    }
                    recent.append((item, feature)); if recent.count > 40 { recent.removeFirst() }
                    if i % 20 == 0 { guard generation == token else { return }; similar = groups; try? await Task.sleep(nanoseconds: 100_000_000) }
                }
                guard generation == token else { return }; similar = groups
            }
            guard generation == token else { return }; busy = false; progress = ""; notice = "扫描完成，跳过 \(skipped) 个无法本地读取或不支持的候选资源。"
        }
    }
    func delete(_ ids: Set<String>) async {
        guard !deleting, !ids.isEmpty else { return }; stop(); deleting = true; defer { deleting = false }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
        do { try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }; selected.subtract(ids); reload(); notice = "删除成功，请在系统照片的最近删除中查看。" }
        catch { notice = "未完成删除：\(error.localizedDescription)" }
    }
    func clearCache() { stop(); Images.shared.clear(); let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoCleaner", isDirectory: true); if FileManager.default.fileExists(atPath: folder.path) { do { try FileManager.default.removeItem(at: folder) } catch { notice = error.localizedDescription; return } }; notice = "已清理本 App 的缩略图缓存及专用临时目录。" }
}
@main struct PhotoCleanerApp: App { var body: some Scene { WindowGroup { Home() } } }
@MainActor struct Home: View {
    @StateObject private var library = Library()
    @Environment(\.scenePhase) private var phase
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("让相册轻一点").font(.largeTitle.bold())
                    Text("本地检测 · 由你决定保留什么").foregroundStyle(.secondary)
                    if library.permission == .authorized || library.permission == .limited {
                        VStack(alignment: .leading) { Text("可访问资源").font(.subheadline); Text("\(library.items.count)").font(.system(size: 48, weight: .bold, design: .rounded)); if library.permission == .limited { Text("当前仅授权部分照片，可在系统设置扩大范围。").font(.caption) } }.frame(maxWidth: .infinity, alignment: .leading).padding(24).background(Color.teal.opacity(0.13), in: RoundedRectangle(cornerRadius: 24))
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                            ForEach(Category.allCases) { category in NavigationLink { Gallery(library: library, category: category) } label: { VStack(alignment: .leading, spacing: 12) { Image(systemName: category.icon).font(.title2).foregroundStyle(.teal); Text(category.rawValue).font(.headline); Text(category == .similar || category == .duplicates ? (library.list(category).isEmpty ? "按需扫描" : "\(library.list(category).count) 项") : "\(library.list(category).count) 项").font(.caption).foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading).padding(18).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20)) }.buttonStyle(.plain) }
                        }
                        Button { library.clearCache() } label: { Label("清理 App 缓存", systemImage: "sparkles") }.buttonStyle(.bordered)
                        Text("文件大小为估算值；删除后通常进入最近删除，不代表立即释放空间。").font(.footnote).foregroundStyle(.secondary)
                    } else { Button("授权访问相册") { Task { await library.authorize() } }.buttonStyle(.borderedProminent); if library.permission == .denied || library.permission == .restricted { Button("打开系统设置") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } } } }
                }.padding(20)
            }.background(Color(uiColor: .systemGroupedBackground)).navigationTitle("照片清理").navigationBarTitleDisplayMode(.inline)
        }.task { library.reload() }.onChange(of: phase) { value in if value == .background { library.stop() }; if value == .active && !library.deleting && !library.busy { if PHPhotoLibrary.authorizationStatus(for: .readWrite) != library.permission { library.reload() } } }
        .alert("提示", isPresented: Binding(get: { !library.notice.isEmpty }, set: { if !$0 { library.notice = "" } })) { Button("好") { library.notice = "" } } message: { Text(library.notice) }
    }
}
@MainActor struct Gallery: View {
    @ObservedObject var library: Library
    let category: Category
    @State private var preview: Item?
    @State private var confirm = false
    @State private var pending = Set<String>()
    @State private var limit = 120
    private var grouped: Bool { category == .duplicates || category == .similar }
    private var visible: [Item] { Array(library.list(category).prefix(limit)) }
    private var chosen: Set<String> { library.selected.intersection(Set(library.list(category).map(\.id))) }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if grouped { Button(library.busy ? "停止扫描" : "开始扫描") { if library.busy { library.stop() } else { library.scan(category) } }.buttonStyle(.borderedProminent).disabled(library.deleting); Text(category == .similar ? "仅比较一小时内、最近40张候选；相似结果需人工核对。" : "同尺寸候选按原始资源 SHA-256 核验；跳过云端未下载及多资源照片。").font(.footnote).foregroundStyle(.secondary) }
                if library.busy { ProgressView(library.progress.isEmpty ? "扫描中" : library.progress) }
                HStack { Text("\(library.list(category).count) 项"); Spacer(); Button("全选本分类") { library.selected.formUnion(library.list(category).map(\.id)) }; Button("取消") { library.selected.subtract(library.list(category).map(\.id)) } }.font(.subheadline)
                if grouped { Button("每组保留首张，选择其余") { for group in library.groups(category) { if let first = group.items.first { library.selected.remove(first.id) }; library.selected.formUnion(group.items.dropFirst().map(\.id)) } }.font(.subheadline) }
                if grouped {
                    ForEach(Array(library.groups(category).prefix(limit))) { group in VStack(alignment: .leading) { Text("一组 · \(group.items.count) 张").font(.headline); grid(group.items) } }
                } else { grid(visible) }
                if (grouped ? library.groups(category).count : library.list(category).count) > limit { Button("加载更多") { limit += 120 }.frame(maxWidth: .infinity) }
            }.padding()
        }.navigationTitle(category.rawValue).navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { Button { pending = chosen; confirm = true } label: { Text("删除所选 \(chosen.count) 项").frame(maxWidth: .infinity).padding(8) }.buttonStyle(.borderedProminent).tint(.red).disabled(chosen.isEmpty || library.deleting).padding().background(.regularMaterial) }
        .confirmationDialog("删除 \(pending.count) 项？", isPresented: $confirm, titleVisibility: .visible) { Button("确认删除", role: .destructive) { let ids = pending; Task { await library.delete(ids) } }; Button("取消", role: .cancel) {} } message: { Text("照片通常会进入系统「最近删除」，保留约30天。请确认已保留所需照片。") }
        .sheet(item: $preview) { item in Preview(item: item) }
    }
    func grid(_ items: [Item]) -> some View { LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) { ForEach(items) { item in ZStack(alignment: .topTrailing) { Thumb(item: item).onTapGesture { preview = item }; Button { library.toggle(item) } label: { Image(systemName: library.selected.contains(item.id) ? "checkmark.circle.fill" : "circle").font(.title2).foregroundStyle(library.selected.contains(item.id) ? Color.teal : Color.white).padding(8).background(.black.opacity(0.3), in: Circle()) }.buttonStyle(.plain).accessibilityLabel(library.selected.contains(item.id) ? "取消选择" : "选择照片") } } } }
}
struct Thumb: View {
    let item: Item
    @State private var image: UIImage?
    var body: some View { Color.gray.opacity(0.12).aspectRatio(1, contentMode: .fit).overlay { GeometryReader { proxy in if let image = image { Image(uiImage: image).resizable().scaledToFill().frame(width: proxy.size.width, height: proxy.size.height).clipped() } else { Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity).foregroundStyle(.secondary) } } }.overlay(alignment: .bottomLeading) { if item.asset.mediaType == .video { Text("▶ \(Int(item.asset.duration))s").font(.caption2).padding(4).background(.black.opacity(0.6)).foregroundStyle(.white) } }.clipped().task(id: item.id) { image = await Images.shared.image(item, size: 320) } }
}
struct Preview: View {
    let item: Item
    @Environment(\.dismiss) var dismiss
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var loading = true
    var body: some View { NavigationStack { VStack { Spacer(); if let player = player { VideoPlayer(player: player).frame(minHeight: 260) } else if let image = image { Image(uiImage: image).resizable().scaledToFit() } else if loading { ProgressView() } else { Text("无法读取资源，请检查 iCloud 网络或权限。") }; Spacer(); Text("\(item.asset.pixelWidth) × \(item.asset.pixelHeight) · 估算 \(ByteCountFormatter.string(fromByteCount: item.estimate, countStyle: .file))").font(.footnote).padding() }.navigationTitle("预览").toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }.task { if item.asset.mediaType == .video { let options = PHVideoRequestOptions(); options.isNetworkAccessAllowed = true; player = await withCheckedContinuation { c in PHImageManager.default().requestPlayerItem(forVideo: item.asset, options: options) { result, _ in c.resume(returning: result.map { AVPlayer(playerItem: $0) }) } } } else { image = await Images.shared.image(item, size: 1800, network: true, fit: true) }; loading = false }.onDisappear { player?.pause() } } }
}
