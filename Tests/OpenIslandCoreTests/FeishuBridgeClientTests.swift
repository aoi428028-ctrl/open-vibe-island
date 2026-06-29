import Foundation
import Testing
@testable import OpenIslandCore

struct FeishuBridgeClientTests {
    private func makeTempHome() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ovi-feishu-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func writeConfig(_ contents: String, home: URL) throws {
        let dir = home.appendingPathComponent(".config/vibe-island-feishu")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try contents.write(
            to: dir.appendingPathComponent("config.toml"),
            atomically: true,
            encoding: .utf8
        )
    }

    @Test
    func environmentOverrideWinsOverConfig() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeConfig("sock_path = \"/from/config.sock\"\n", home: home)

        let url = FeishuBridgeClient.resolveSocketURL(
            environment: ["VIBE_ISLAND_FEISHU_SOCKET": "/from/env.sock"],
            home: home
        )

        #expect(url?.path == "/from/env.sock")
    }

    @Test
    func readsSockPathFromConfig() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeConfig(
            """
            app_id = "cli_demo"
            sock_path = "/Users/demo/.vibe-island-feishu/run.sock"
            local_timeout_ms = 30000
            """,
            home: home
        )

        let url = FeishuBridgeClient.resolveSocketURL(environment: [:], home: home)

        #expect(url?.path == "/Users/demo/.vibe-island-feishu/run.sock")
    }

    @Test
    func fallsBackToDefaultSocketWhenNoConfig() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let url = FeishuBridgeClient.resolveSocketURL(environment: [:], home: home)

        #expect(url?.path == home.appendingPathComponent(".vibe-island-feishu/run.sock").path)
    }

    @Test
    func localTimeoutReadsConfigValue() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeConfig("local_timeout_ms = 5000\n", home: home)

        #expect(FeishuBridgeClient.localTimeoutMs(home: home) == 5_000)
    }

    @Test
    func localTimeoutDefaultsTo30sWithoutConfig() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        #expect(FeishuBridgeClient.localTimeoutMs(home: home) == 30_000)
    }
}
