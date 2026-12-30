import AirSignCore
import SwiftUI

struct ApplicationRow: View {
    let app: AppStatus
    let enabled: Bool
    let refresh: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: "app.badge.checkmark")
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(.blue)
                .frame(width: 46, height: 46)
                .background(.blue.opacity(0.09), in: .rect(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(app.name).font(.headline)
                    Text("v\(app.version)").font(.caption).foregroundStyle(.secondary)
                }
                Text(app.bundleID).font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if let failure = app.failure {
                    Text(failure).foregroundStyle(.red)
                    if let retry = app.retryAt { Text("下次重试 \(retry.formatted())").font(.caption) }
                } else if let message = app.refreshMessage {
                    Text(message)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 10)
            if let expiry = app.expiration {
                let expired = expiry <= Date()
                VStack(alignment: .trailing, spacing: 5) {
                    Text(expired ? "已过期" : "剩余 \(expiry, style: .relative)")
                        .foregroundStyle(expired ? Color.red : Color.primary)
                        .font(.callout.weight(.medium))
                    Text(expiry.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("续签", systemImage: "arrow.clockwise", action: refresh)
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .disabled(!enabled)
        }
        .padding(18)
        .background(.background, in: .rect(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(.quaternary, lineWidth: 1)
        }
        .help("团队 \(app.teamID)")
    }
}
