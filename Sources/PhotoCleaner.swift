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
    @Published var permission: PHAuthorizationStatus = .notDetermined
    @Published var items: [Item] = []
    @Published var duplicates: [PhotoGroup] = []
    @Published var similar: [PhotoGroup] = []
    @Published var selected = Set<String>()
    @Published var progress = ""
    @Published var notice = ""
    @Published var busy = false
    @Published var deleting = false
    @Published var isRequestingAccess = false
    @Published var showAlert = false
    @Published var alertTitle = ""
    @Published var alertMessage = ""
    @Published var showSettingsAction = false
    @Published var permissionDebug = ""
    private var pendingAuthorizationID: UUID?
    private var authorizationWatchdog: Task<Void, Never>?
    private var observingLibrary = false
    private var job: Task<Void, Never>?
    private var generation = UUID()
    private let scanner = Scanner()
    // Do not touch PHPhotoLibrary during model initialization. Registration can
    // itself trigger a privacy prompt before the application becomes active.
    override init() { super.init() }
    deinit { if observingLibrary { PHPhotoLibrary.shared().unregisterChangeObserver(self) } }
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self, self.hasPhotoAccess else { return }
            self.reload()
        }
    }
    private var hasPhotoAccess: Bool { permission == .authorized || permission == .limited }

    private func trace(_ message: String, show: Bool = true) {
        let line = "V1.1.2 · \(message)"
        NSLog("[PhotoCleaner Authorization] %@", line)
        if show { permissionDebug = line }
    }
    private func stopObserving() {
        guard observingLibrary else { return }
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
        observingLibrary = false
    }
    private func startObservingIfAuthorized() {
        guard hasPhotoAccess, !observingLibrary else { return }
        PHPhotoLibrary.shared().register(self)
        observingLibrary = true
        trace("权限已获准，已注册相册监听器", show: false)
    }

    func present(_ title: String, _ message: String, settings: Bool = false) {
        alertTitle = title; alertMessage = message; showSettingsAction = settings; showAlert = true
    }
    func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
    private func statusName(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined（尚未决定）"
        case .restricted: return "restricted（系统限制）"
        case .denied: return "denied（已拒绝）"
        case .authorized: return "authorized（完全访问）"
        case .limited: return "limited（部分访问）"
        @unknown default: return "unknown（未知状态）"
        }
    }

    private func finishAuthorization(_ status: PHAuthorizationStatus, source: String) {
        authorizationWatchdog?.cancel()
        authorizationWatchdog = nil
        pendingAuthorizationID = nil
        isRequestingAccess = false
        permission = status
        trace("\(source)：\(statusName(status))")
        switch status {
        case .authorized, .limited:
            reload()
        case .denied:
            clearUnauthorizedState()
            present("尚未获得照片权限", "请在系统设置中允许照片访问。", settings: true)
        case .restricted:
            clearUnauthorizedState()
            present("照片访问受限", "请检查屏幕使用时间或设备管理策略。", settings: true)
        case .notDetermined:
            present("系统尚未完成授权", "系统回调仍显示尚未决定，请保持 App 在前台后重试，并记录诊断信息。")
        @unknown default:
            present("无法确认权限状态", "请检查 iPhone 的照片隐私设置后重试。", settings: true)
        }
    }

    func authorize() {
        guard pendingAuthorizationID == nil else { return }
        guard UIApplication.shared.applicationState == .active else {
            trace("App 尚未处于 active 状态，请返回前台后重试")
            return
        }
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        permission = current
        trace("用户点击授权；active；\(statusName(current)) · Bundle ID：\(Bundle.main.bundleIdentifier ?? "unknown")")
        switch current {
        case .authorized, .limited:
            reload()
        case .denied:
            clearUnauthorizedState()
            present("需要在设置中开启权限", "iOS 已经记录过你的选择，请在设置中修改照片权限。", settings: true)
        case .restricted:
            clearUnauthorizedState()
            present("照片访问受限", "请检查屏幕使用时间或设备管理限制。", settings: true)
        case .notDetermined:
            let requestID = UUID()
            pendingAuthorizationID = requestID
            isRequestingAccess = true
            trace("用户触发 readWrite 授权请求；等待系统回调")
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.trace("PhotoKit 回调：\(self.statusName(status))", show: false)
                    guard self.pendingAuthorizationID == requestID else { return }
                    self.finishAuthorization(status, source: "系统回调")
                }
            }

            // A timeout is diagnostic only. Keep this request pending and accept
            // a late callback; do not present a competing modal alert or send
            // duplicate requests while the system may still be prompting.
            authorizationWatchdog = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                guard let self, self.pendingAuthorizationID == requestID else { return }
                self.trace("30 秒尚未收到回调；仍等待系统响应。如无系统弹窗，请截图并完全退出 App 后重试。")
                if UIApplication.shared.applicationState == .active {
                    let latest = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                    if latest != .notDetermined {
                        self.finishAuthorization(latest, source: "超时后复查")
                    }
                }
            }
        @unknown default:
            present("无法确认权限状态", "请检查 iPhone 的照片隐私设置后重试。", settings: true)
        }
    }

    func refreshAccess() {
        guard UIApplication.shared.applicationState == .active else { return }
        // Checking an existing decision is safe; no observer, fetch or image
        // manager is created here unless access has already been granted.
        let latest = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if pendingAuthorizationID != nil {
            if latest != .notDetermined {
                finishAuthorization(latest, source: "返回前台复查")
            }
            return
        }
        permission = latest
        trace("前台状态检查：\(statusName(latest))")
        if hasPhotoAccess { reload() } else { clearUnauthorizedState() }
    }
    private func clearUnauthorizedState() {
        stop()
        if observingLibrary {
            stopObserving()
            Images.shared.clear()
        }
        items = []; selected = []; duplicates = []; similar = []
    }
    func reload() {
        stop()
        permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard hasPhotoAccess else { clearUnauthorizedState(); return }
        duplicates = []; similar = []; Images.shared.clear()
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result: PHFetchResult<PHAsset> = PHAsset.fetchAssets(with: options)
        var new: [Item] = []
        result.enumerateObjects { asset, _, _ in new.append(Item(asset: asset)) }
        items = new
        selected.formIntersection(Set(new.map(\.id)))
        startObservingIfAuthorized()
        trace("已加载 \(items.count) 项资源", show: false)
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
    private var hasAccess: Bool { library.permission == .authorized || library.permission == .limited }
    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if hasAccess {
                        overview
                        Text("智能整理").font(.title3.weight(.semibold))
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(Category.allCases) { category in
                                NavigationLink { Gallery(library: library, category: category) } label: {
                                    CategoryCard(category: category, detail: detail(for: category))
                                }.buttonStyle(.plain)
                            }
                        }
                        cacheCard
                        Text("所有分析均在本机进行。文件大小为估算值；删除的照片通常会进入系统“最近删除”。")
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 2)
                    } else { permissionCard }
                }
                .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 32)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("照片清理").navigationBarTitleDisplayMode(.inline)
        }
        .tint(Color(red: 0.12, green: 0.53, blue: 0.50))
        .task { if phase == .active { library.refreshAccess() } }
        .onChange(of: phase) { value in
            if value == .active { library.refreshAccess() }
            if value == .background { library.stop() }
        }
        .alert(library.alertTitle, isPresented: $library.showAlert) {
            if library.showSettingsAction { Button("打开设置") { library.openSettings() } }
            Button("好", role: .cancel) {}
        } message: { Text(library.alertMessage) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("整理相册，留住重要瞬间")
                .font(.system(size: 28, weight: .bold, design: .rounded)).foregroundStyle(.primary)
            Text("快速找到可整理的照片与视频").font(.subheadline).foregroundStyle(.secondary)
        }.padding(.top, 4)
    }

    private var overview: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 7) {
                Text("当前可访问资源").font(.subheadline).foregroundStyle(.secondary)
                Text(library.items.count.formatted()).font(.system(size: 38, weight: .semibold, design: .rounded)).foregroundStyle(.primary)
                Text(library.permission == .limited ? "部分照片访问权限" : "照片与视频").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Image(systemName: "photo.stack").font(.system(size: 34)).foregroundStyle(Color.teal)
                .frame(width: 76, height: 76).background(Color.teal.opacity(0.10), in: RoundedRectangle(cornerRadius: 22))
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.primary.opacity(0.04), lineWidth: 1))
    }

    private var permissionCard: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.on.rectangle.angled").font(.system(size: 38)).foregroundStyle(Color.teal)
                .frame(width: 88, height: 88).background(Color.teal.opacity(0.10), in: Circle())
            Text("访问照片与视频").font(.title2.weight(.semibold))
            Text("授权后，照片清理才能读取缩略图、识别截图和重复照片。所有分析都在你的 iPhone 本机完成，不会上传照片。")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(4)
            Button { library.authorize() } label: {
                HStack(spacing: 9) {
                    if library.isRequestingAccess { ProgressView().tint(.white) } else { Image(systemName: "lock.open") }
                    Text(library.isRequestingAccess ? "等待系统授权…" : "授权访问相册").fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 14).foregroundStyle(.white)
                .background(Color.teal, in: RoundedRectangle(cornerRadius: 14))
            }.disabled(library.isRequestingAccess)
            if library.permission == .denied || library.permission == .restricted {
                Button("前往系统设置", action: library.openSettings).font(.subheadline.weight(.semibold))
            }
            Text("你可以随时在 iPhone「设置 → 隐私与安全性 → 照片」中修改权限。")
                .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
            if !library.permissionDebug.isEmpty {
                Text(library.permissionDebug)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
        }
        .padding(24).frame(maxWidth: .infinity)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.primary.opacity(0.04), lineWidth: 1))
    }

    private var cacheCard: some View {
        Button { library.clearCache() } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles").font(.title3).foregroundStyle(.teal)
                    .frame(width: 42, height: 42).background(Color.teal.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text("清理 App 缓存").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text("仅清理本 App 的缩略图缓存和临时文件").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(15).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        }.buttonStyle(.plain)
    }

    private func detail(for category: Category) -> String {
        switch category {
        case .screenshots: return "\(library.list(category).count) 张截图"
        case .duplicates: return library.duplicates.isEmpty ? "扫描完全相同的照片" : "\(library.list(category).count) 张待检查"
        case .similar: return library.similar.isEmpty ? "查找相似照片组合" : "\(library.list(category).count) 张待检查"
        case .videos: return "\(library.list(category).count) 个视频"
        case .large: return "\(library.list(category).count) 个大文件"
        case .all: return "\(library.list(category).count) 项资源"
        }
    }
}

struct CategoryCard: View {
    let category: Category
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Image(systemName: category.icon).font(.system(size: 20, weight: .medium)).foregroundStyle(Color.teal)
                    .frame(width: 42, height: 42).background(Color.teal.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(category.rawValue).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 116, alignment: .leading).padding(15)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.primary.opacity(0.04), lineWidth: 1))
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
