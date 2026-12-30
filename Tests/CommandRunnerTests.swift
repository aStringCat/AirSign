import Foundation
import Testing
@testable import AirSignCore

struct CommandRunnerTests {
    @Test func capturesStandardOutputAndRejectsOversizedOutput() async throws {
        let runner = CommandRunner()
        let output = try await runner.run("/bin/echo", ["hello"], timeout: 5)
        #expect(String(decoding: output, as: UTF8.self) == "hello\n")

        do {
            _ = try await runner.run("/bin/dd", ["if=/dev/zero", "bs=1048576", "count=17"], timeout: 10)
            Issue.record("超出上限的输出应当被拒绝")
        } catch CommandError.outputTooLarge {
        } catch {
            Issue.record("意外的错误：\(error)")
        }
    }
}
