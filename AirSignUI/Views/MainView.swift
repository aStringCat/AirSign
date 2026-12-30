import AirSignCore
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @Bindable var model: AirSignModel
    @State private var importing = false
    @State private var pending: ImportRequest?
    @State private var targeted = false

    var body: some View {
        HSplitView {
            DeviceSidebar(model: model).frame(minWidth: 260, maxWidth: 340).background(.regularMaterial)
            detail
                .frame(minWidth: 450, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
                .navigationTitle("AirSign")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("刷新设备", systemImage: "arrow.clockwise") { Task { await model.reload() } }
                            .keyboardShortcut("r")
                            .disabled(model.busy || model.checking)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("导入 IPA", systemImage: "plus") { importing = true }
                            .buttonStyle(.glassProminent)
                            .tint(.blue)
                            .keyboardShortcut("o")
                            .disabled(!model.canInstall)
                    }
                }
        }
        .frame(minWidth: 800, minHeight: 440)
        .task { await model.monitor() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            Task { await model.reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.reload() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data]) {
            switch $0 {
            case .success(let file): _ = select(file)
            case .failure(let error): model.report(error.localizedDescription)
            }
        }
        .sheet(item: $pending) { request in
            InstallSheet(request: request) { team, bundle in
                Task { await model.install(request.file, device: request.device, team: team, bundle: bundle) }
            }
        }
        .alert("AirSign", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.clearFeedback() } })) {
            Button("好") { model.clearFeedback() }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let device = model.selected {
                DeviceHeader(device: device, checking: model.checking)
            }
            if model.visibleApps.isEmpty {
                emptyView
            } else {
                Text("已安装应用").font(.title3.bold())
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(model.visibleApps) { app in
                            ApplicationRow(app: app, enabled: model.canInstall) {
                                Task { await model.refresh(app) }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: .infinity)
            }
            if let operation = model.operation {
                ProgressView(operation).controlSize(.small)
            } else if let message = model.message {
                Label(message, systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else if model.canInstall && !model.visibleApps.isEmpty {
                Label("拖入 IPA 文件安装", systemImage: "square.and.arrow.down")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 30)
        .padding(.top, 24)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            LinearGradient(colors: [Color.blue.opacity(0.07), .clear], startPoint: .topLeading, endPoint: .center)
        }
        .overlay {
            if targeted && model.canInstall {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(.blue, lineWidth: 2)
                    .fill(.blue.opacity(0.07))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { files, _ in
            guard files.count == 1, let file = files.first else { return false }
            return select(file)
        } isTargeted: { targeted = $0 }
    }

    @ViewBuilder private var emptyView: some View {
        if model.devices.isEmpty && model.checking {
            ProgressView("正在查找设备").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.deviceError {
            ContentUnavailableView("无法查询设备", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if model.selected == nil {
            ContentUnavailableView("暂无已配对设备", systemImage: "ipad.and.iphone",
                                   description: Text("在 Xcode 的 Device Hub 中配对设备。"))
        } else if model.selected?.online != true {
            ContentUnavailableView("等待设备连接", systemImage: "wifi",
                                   description: Text("解锁设备并保持在同一局域网，或通过 USB 连接。"))
        } else {
            VStack(spacing: 18) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 36, weight: .regular))
                    .foregroundStyle(.blue)
                Text("拖入 IPA 文件安装").font(.title3.weight(.medium))
                Button("选择文件") { importing = true }.buttonStyle(.glass).disabled(!model.canInstall)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.blue.opacity(0.035), in: .rect(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22).strokeBorder(.blue.opacity(0.3),
                                                                  style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
            }
        }
    }

    private func select(_ file: URL) -> Bool {
        guard let device = model.selected, model.canInstall else {
            model.report("请选择已解锁的在线设备。")
            return false
        }
        guard file.isFileURL, file.pathExtension.lowercased() == "ipa" else {
            model.report("请选择一个 IPA 文件。")
            return false
        }
        pending = ImportRequest(file: file, device: device)
        return true
    }
}
