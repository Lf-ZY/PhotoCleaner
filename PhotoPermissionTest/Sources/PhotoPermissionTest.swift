import SwiftUI
import UIKit
import Photos
import PhotosUI

enum ProbeMode: String {
    case readWrite = "readWrite"
    case addOnly = "addOnly"
    var level: PHAccessLevel { self == .readWrite ? .readWrite : .addOnly }
    var title: String { self == .readWrite ? "读取与修改权限" : "仅添加权限" }
}

@MainActor final class Probe: ObservableObject {
    @Published private(set) var readWrite = "未检查"
    @Published private(set) var addOnly = "未检查"
    @Published private(set) var picker = "未测试"
    @Published private(set) var pending: ProbeMode?
    @Published private(set) var timedOut = false
    @Published private(set) var log: [String] = []
    @Published private(set) var copied = false
    private var requestID: UUID?
    private var watchdog: Task<Void, Never>?

    init() {
        record("启动：未调用 PhotoKit，不注册监听器")
        record("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") · iOS \(UIDevice.current.systemVersion)")
        record("Bundle ID: \(Bundle.main.bundleIdentifier ?? "?")")
        record("Info.plist 读写声明：\(hasKey("NSPhotoLibraryUsageDescription") ? "存在" : "缺失")；添加声明：\(hasKey("NSPhotoLibraryAddUsageDescription") ? "存在" : "缺失")")
    }

    private func hasKey(_ key: String) -> Bool {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    func record(_ value: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        let line = "\(fmt.string(from: Date()))  \(value)"
        log.append(line)
        NSLog("[PhotoPermissionTest] %@", line)
    }
    private func label(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .authorized: return "authorized"
        case .limited: return "limited"
        case .denied: return "denied"
        case .restricted: return "restricted"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }
    private func update(_ mode: ProbeMode, _ status: PHAuthorizationStatus) {
        if mode == .readWrite { readWrite = label(status) }
        else { addOnly = label(status) }
    }
    func check() {
        guard pending == nil else { return }
        guard UIApplication.shared.applicationState == .active else { record("状态检查取消：App 不在前台"); return }
        for mode in [ProbeMode.readWrite, .addOnly] {
            let status = PHPhotoLibrary.authorizationStatus(for: mode.level)
            update(mode, status)
            record("状态检查 \(mode.rawValue): \(label(status))")
        }
    }
    func request(_ mode: ProbeMode) {
        guard pending == nil else { return }
        guard UIApplication.shared.applicationState == .active else { record("未发起请求：App 不在 active 状态"); return }
        let id = UUID()
        requestID = id
        pending = mode
        timedOut = false
        record("用户点击 \(mode.rawValue)；App active")
        // The timer is created before calling any permission API. It reports
        // delay without cancelling the real system request or presenting a modal.
        watchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            guard let self, self.requestID == id else { return }
            self.timedOut = true
            self.record("30 秒未收到 \(mode.rawValue) 回调；保留请求等待。若始终无系统弹窗，请复制日志、完全退出后再测试其他项目。")
        }
        let before = PHPhotoLibrary.authorizationStatus(for: mode.level)
        update(mode, before)
        record("\(mode.rawValue) 请求前状态：\(label(before))")
        guard before == .notDetermined else {
            record("系统已有决定，不重复申请；可在设置更改权限")
            finish(id, mode: mode, status: before)
            return
        }
        record("即将调用 PHPhotoLibrary.requestAuthorization(\(mode.rawValue))")
        PHPhotoLibrary.requestAuthorization(for: mode.level) { [weak self] status in
            Task { @MainActor [weak self] in
                self?.finish(id, mode: mode, status: status)
            }
        }
        record("requestAuthorization 已返回，等待回调")
    }
    private func finish(_ id: UUID, mode: ProbeMode, status: PHAuthorizationStatus) {
        record("\(mode.rawValue) 结果：\(label(status))")
        guard requestID == id else { return }
        watchdog?.cancel()
        watchdog = nil
        requestID = nil
        pending = nil
        timedOut = false
        update(mode, status)
        // No fetch, no image loading, no writing or change observer registration.
    }
    func pickerStarted() { picker = "已打开，等待选择"; record("用户打开系统 PHPicker（不请求 PhotoKit 全库访问）") }
    func pickerFinished(_ count: Int) {
        picker = count == 0 ? "取消或未选择" : "选择成功：\(count) 项"
        record("PHPicker 返回 \(count) 项；仅统计数量，未读取内容")
    }
    func copy() {
        UIPasteboard.general.string = log.joined(separator: "\n")
        copied = true
    }
}

struct PickerProbe: UIViewControllerRepresentable {
    var complete: (Int) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        // Default configuration deliberately avoids binding to PHPhotoLibrary.
        var configuration = PHPickerConfiguration()
        configuration.selectionLimit = 1
        configuration.filter = .images
        let controller = PHPickerViewController(configuration: configuration)
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PickerProbe
        init(parent: PickerProbe) { self.parent = parent }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.complete(results.count)
        }
    }
}

@main struct PhotoPermissionTestApp: App {
    var body: some Scene { WindowGroup { ProbeHome() } }
}

@MainActor struct ProbeHome: View {
    @StateObject private var probe = Probe()
    @Environment(\.scenePhase) private var phase
    @State private var showingPicker = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label("独立 PhotoKit 诊断", systemImage: "checkmark.shield")
                        .font(.title2.bold()).foregroundStyle(.indigo)
                    Text("先测试系统照片选择器，再测试读写权限。如请求超时，复制日志并完全退出 App，再打开测试另一项。两种授权级别可能相互影响。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    testCard("系统照片选择器", icon: "photo.on.rectangle", state: probe.picker,
                             detail: "仅检查能否打开并选择一项，不读取照片内容。", action: "打开照片选择器") {
                        probe.pickerStarted()
                        showingPicker = true
                    }
                    testCard("读取与修改权限", icon: "photo.stack", state: probe.readWrite,
                             detail: "请求 PhotoKit readWrite，不扫描、不删除。", action: "申请读写权限") {
                        probe.request(.readWrite)
                    }
                    testCard("仅添加权限", icon: "plus.square.on.square", state: probe.addOnly,
                             detail: "请求 PhotoKit addOnly，不实际保存照片。", action: "申请仅添加权限") {
                        probe.request(.addOnly)
                    }
                    if let pending = probe.pending {
                        HStack(alignment: .top) {
                            ProgressView()
                            VStack(alignment: .leading, spacing: 5) {
                                Text("等待 \(pending.title)").font(.headline)
                                if probe.timedOut {
                                    Text("超过30秒没有回调。若授权窗未出现，先复制日志，再完全退出 App 重试另一项。").font(.subheadline)
                                }
                            }
                        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                    }
                    HStack {
                        Button("刷新权限状态") { probe.check() }
                            .buttonStyle(.bordered).disabled(probe.pending != nil)
                        Spacer()
                        Button("打开系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }.buttonStyle(.bordered)
                    }
                    HStack {
                        Text("实时诊断记录").font(.headline)
                        Spacer()
                        Button(probe.copied ? "已复制" : "复制日志") { probe.copy() }
                            .buttonStyle(.bordered)
                    }
                    Text(probe.log.joined(separator: "\n"))
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    Text("所有诊断都在设备本地运行。本工具不会读取、保存、删除或上传照片。").font(.footnote).foregroundStyle(.secondary)
                }.padding(20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("相册权限测试")
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(.indigo)
        .sheet(isPresented: $showingPicker) {
            PickerProbe { count in
                showingPicker = false
                probe.pickerFinished(count)
            }.interactiveDismissDisabled()
        }
        .onChange(of: phase) { newPhase in
            switch newPhase {
            case .active: probe.record("scenePhase: active")
            case .inactive: probe.record("scenePhase: inactive")
            case .background: probe.record("scenePhase: background")
            @unknown default: break
            }
        }
    }

    private func testCard(_ title: String, icon: String, state: String, detail: String, action: String, run: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.headline)
            Text(state).font(.system(.subheadline, design: .monospaced)).foregroundStyle(.indigo)
            Text(detail).font(.footnote).foregroundStyle(.secondary)
            Button(action, action: run)
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(probe.pending != nil || showingPicker)
        }.padding(15).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}
