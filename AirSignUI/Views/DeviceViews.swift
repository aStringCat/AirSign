import AirSignCore
import SwiftUI

struct DeviceSidebar: View {
    @Bindable var model: AirSignModel

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $model.selection) {
                Section("设备") {
                    ForEach(model.devices, id: \.udid) { device in
                        let status = device.connectionPresentation
                        HStack(spacing: 11) {
                            Image(systemName: device.symbol)
                                .font(.title2)
                                .frame(width: 26)
                                .foregroundStyle(model.selection == device.udid ? Color.white :
                                                 device.online ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(device.name).font(.body.weight(.medium))
                                Text(status.label)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            Spacer()
                            Circle().fill(status.color).frame(width: 7, height: 7)
                                .overlay(Circle().strokeBorder(.white.opacity(0.8), lineWidth: 0.8))
                        }
                        .padding(.vertical, 7)
                        .tag(device.udid)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .listStyle(.sidebar)
            .disabled(model.busy)
            if let error = model.serviceError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .textSelection(.enabled)
                    .lineLimit(1)
            }
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                Text("自动续签").lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Spacer()
                Toggle("自动续签", isOn: Binding(get: { model.serviceEnabled == true }, set: { enabled in
                    Task { await model.setService(enabled) }
                }))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .disabled(model.busy || model.serviceEnabled == nil)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
    }
}

private extension Device {
    var symbol: String {
        switch family {
        case "iPad": "ipad"
        case "iPhone": "iphone"
        default: "ipad.and.iphone"
        }
    }

    var connectionPresentation: (label: String, icon: String, color: Color) {
        switch connection {
        case .locked: ("已锁定", "lock.fill", .orange)
        case .offline: ("离线", "wifi.slash", .gray)
        case .connected:
            switch transport {
            case "localNetwork": ("局域网 · 在线", "wifi", .green)
            case "wired": ("USB · 在线", "cable.connector", .green)
            default: ("在线", "wifi", .green)
            }
        }
    }
}

struct DeviceHeader: View {
    let device: Device
    let checking: Bool

    var body: some View {
        let status = device.connectionPresentation
        HStack(spacing: 16) {
            Image(systemName: device.symbol)
                .font(.system(size: 32, weight: .medium))
                .foregroundStyle(.blue)
                .frame(width: 58, height: 58)
                .glassEffect(.regular.tint(.blue.opacity(0.08)), in: .rect(cornerRadius: 17))
            VStack(alignment: .leading, spacing: 4) {
                Text(device.name).font(.title.bold())
                Text("\(device.family == "iPad" ? "iPadOS" : "iOS") \(device.version)")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 7) {
                if checking && !device.online {
                    ProgressView().controlSize(.small)
                    Text("正在连接")
                } else {
                    Image(systemName: status.icon)
                    Text(status.label)
                }
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .glassEffect()
        }
        .contextMenu {
            Button("复制设备 UDID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(device.udid, forType: .string)
            }
        }
        .help(device.udid)
    }
}
