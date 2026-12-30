import SwiftUI

@main
struct Probe: App {
    @AppStorage("count") private var count = 0

    var body: some Scene {
        WindowGroup {
            Button("AirSign · \(count)") { count += 1 }
        }
    }
}
