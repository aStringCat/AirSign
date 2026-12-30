import SwiftUI

@main
struct AirSignApp: App {
    @State private var model = AirSignModel()

    var body: some Scene {
        Window("AirSign", id: "main") {
            MainView(model: model)
        }
        .defaultSize(width: 900, height: 570)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)

        MenuBarExtra("AirSign", systemImage: "airplayaudio") {
            StatusMenu(model: model)
        }
    }
}
