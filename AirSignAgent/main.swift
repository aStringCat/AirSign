import AirSignCore
import Darwin
import OSLog

@main
struct AirSignAgent {
    static func main() async {
        let log = Logger(subsystem: "org.airsign", category: "agent")
        do {
            let results = try await AppManager().refresh(automatic: true)
            let failures = results.filter { $0.failure != nil }.count
            if failures > 0 {
                log.error("自动续签失败 \(failures, privacy: .public) 项。请用 airsign list 查看详情。")
                exit(EXIT_FAILURE)
            }
        } catch {
            log.error("本轮自动续签未完成。")
            exit(EXIT_FAILURE)
        }
    }
}
