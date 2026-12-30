import AirSignCore
import SwiftUI

struct ImportRequest: Identifiable {
    let id = UUID()
    let file: URL
    let device: Device
}

struct InstallSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var team = ""
    @State private var bundle = ""
    let request: ImportRequest
    let install: (String, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: "shippingbox.fill").font(.largeTitle).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 4) {
                    Text(request.file.lastPathComponent).font(.headline)
                    Text("安装到 \(request.device.name)").foregroundStyle(.secondary)
                }
            }
            Form {
                TextField("团队 ID", text: $team, prompt: Text("自动选择"))
                TextField("Bundle ID", text: $bundle, prompt: Text("沿用原标识"))
            }
            .formStyle(.columns)
            Text("Xcode 可能会注册设备和 App ID。请确认你有权安装此应用。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("安装") {
                    dismiss()
                    install(team.trimmingCharacters(in: .whitespacesAndNewlines),
                            bundle.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(26)
        .frame(width: 430)
    }
}
