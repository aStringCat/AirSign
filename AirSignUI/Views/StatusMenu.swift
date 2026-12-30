import SwiftUI

struct StatusMenu: View {
    @Environment(\.openWindow) private var openWindow
    let model: AirSignModel

    var body: some View {
        Button("打开 AirSign") {
            openWindow(id: "main")
            NSApp.activate()
        }
        if let status = model.operation ?? model.error ?? model.serviceError ?? model.message { Text(status) }
        Divider()
        Button("刷新设备") { Task { await model.reload() } }
            .disabled(model.busy || model.checking)
        Button(model.serviceEnabled == true ? "停止后台续签" : "启用后台续签") {
            Task { await model.setService(model.serviceEnabled != true) }
        }
        .disabled(model.busy || model.serviceEnabled == nil)
        Divider()
        Button("退出 AirSign") { NSApp.terminate(nil) }
            .disabled(model.busy)
    }
}
