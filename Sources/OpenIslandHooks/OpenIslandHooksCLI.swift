import Foundation
import OpenIslandCore

@main
struct OpenIslandHooksCLI {
    private static let interactiveClaudeHookTimeout: TimeInterval = 24 * 60 * 60

    private enum HookSource: String {
        case codex
        case claude
        case qoder
        case qwen
        case factory
        case droid
        case codebuddy
        case cursor

        var isClaudeFormat: Bool {
            switch self {
            case .claude, .qoder, .qwen, .factory, .droid, .codebuddy:
                return true
            case .codex, .cursor:
                return false
            }
        }
    }

    static func main() {
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard !input.isEmpty else {
                return
            }

            let arguments = Array(CommandLine.arguments.dropFirst())
            let source = hookSource(arguments: arguments)
            let sourceString = rawSourceString(arguments: arguments)
            let decoder = JSONDecoder()
            let client = BridgeCommandClient(socketURL: BridgeSocketLocation.currentURL())

            switch source {
            case .codex:
                let payload = try decoder
                    .decode(CodexHookPayload.self, from: input)
                    .withRuntimeContext(environment: ProcessInfo.processInfo.environment)

                guard let response = try? client.send(.processCodexHook(payload)) else {
                    logStderr("bridge unavailable for codex hook")
                    return
                }

                if let output = try CodexHookOutputEncoder.standardOutput(for: response) {
                    try? FileHandle.standardOutput.write(contentsOf: output)
                }
            case .claude, .qoder, .qwen, .factory, .droid, .codebuddy:
                var payload = try decoder
                    .decode(ClaudeHookPayload.self, from: input)
                    .withRuntimeContext(environment: ProcessInfo.processInfo.environment)
                payload.hookSource = sourceString

                let timeout = payload.hookEventName == .permissionRequest
                    ? interactiveClaudeHookTimeout
                    : 45

                emitClaudeDecision(
                    client: client,
                    payload: payload,
                    rawInput: input,
                    source: sourceString ?? "claude",
                    timeout: timeout
                )
            case .cursor:
                let payload = try decoder.decode(CursorHookPayload.self, from: input)

                let timeout: TimeInterval = payload.isBlockingHook
                    ? Self.interactiveClaudeHookTimeout
                    : 45

                guard let response = try? client.send(.processCursorHook(payload), timeout: timeout) else {
                    return
                }

                if case let .cursorHookDirective(directive) = response {
                    let encoder = JSONEncoder()
                    let output = try encoder.encode(directive)
                    try? FileHandle.standardOutput.write(contentsOf: output)
                    try? FileHandle.standardOutput.write(contentsOf: Data("\n".utf8))
                }
            }
        } catch {
            // Hooks should fail open so the CLI continues working even if the bridge is unavailable.
            logStderr("hook failed: \(error)")
        }
    }

    /// Resolve a Claude hook by racing the local Open Island popup against an optional Feishu
    /// escalation. For non-permission events, or when Feishu forwarding isn't set up, this is
    /// the original local-only path. For `permissionRequest`, whichever side returns a verdict
    /// first wins; when local wins we tell the daemon so its Feishu card stops waiting.
    private static func emitClaudeDecision(
        client: BridgeCommandClient,
        payload: ClaudeHookPayload,
        rawInput: Data,
        source: String,
        timeout: TimeInterval
    ) {
        guard payload.hookEventName == .permissionRequest,
              let feishu = FeishuBridgeClient() else {
            // Local-only path — unchanged behavior.
            guard let response = try? client.send(.processClaudeHook(payload), timeout: timeout) else {
                logStderr("bridge unavailable for claude hook (\(payload.hookEventName.rawValue))")
                return
            }
            if let output = try? ClaudeHookOutputEncoder.standardOutput(for: response) {
                try? FileHandle.standardOutput.write(contentsOf: output)
            }
            return
        }

        let race = PermissionRace()

        DispatchQueue.global().async {
            guard let response = try? client.send(.processClaudeHook(payload), timeout: timeout) else {
                logStderr("bridge unavailable for claude hook (permissionRequest)")
                race.markDead(local: true)
                return
            }
            race.settle((try? ClaudeHookOutputEncoder.standardOutput(for: response)) ?? nil, local: true)
        }

        DispatchQueue.global().async {
            let outcome = feishu.awaitDecision(
                rawPayload: rawInput,
                source: source,
                event: "PermissionRequest",
                localTimeoutMs: FeishuBridgeClient.localTimeoutMs(),
                hookTimeoutMs: Int(timeout * 1000)
            )
            switch outcome {
            case let .decision(data):
                race.settle(data, local: false)
            case .cancelled, .unavailable:
                // Feishu won't carry this one; keep waiting on the local popup.
                race.markDead(local: false)
            }
        }

        let result = race.awaitResult()
        if let output = result.output {
            try? FileHandle.standardOutput.write(contentsOf: output)
        }
        if result.localWon {
            feishu.notifyLocalResolved()
        }
    }

    /// Coordinates the local-popup vs Feishu race for a single permission request. The first
    /// side to `settle` wins; if both `markDead`, the hook fails open with no output.
    private final class PermissionRace: @unchecked Sendable {
        private let lock = NSLock()
        private let ready = DispatchSemaphore(value: 0)
        private var output: Data?
        private var localWon = false
        private var settled = false
        private var localDead = false
        private var feishuDead = false

        func settle(_ data: Data?, local: Bool) {
            lock.lock()
            defer { lock.unlock() }
            guard !settled else { return }
            settled = true
            output = data
            localWon = local
            ready.signal()
        }

        func markDead(local: Bool) {
            lock.lock()
            if local { localDead = true } else { feishuDead = true }
            let bothDead = localDead && feishuDead && !settled
            lock.unlock()
            if bothDead {
                settle(nil, local: true)
            }
        }

        func awaitResult() -> (output: Data?, localWon: Bool) {
            ready.wait()
            lock.lock()
            defer { lock.unlock() }
            return (output, localWon)
        }
    }

    private static func logStderr(_ message: String) {
        guard let data = "[OpenIslandHooks] \(message)\n".data(using: .utf8) else { return }
        try? FileHandle.standardError.write(contentsOf: data)
    }

    private static func hookSource(arguments: [String]) -> HookSource {
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--source", index + 1 < arguments.count {
                return HookSource(rawValue: arguments[index + 1]) ?? .codex
            }

            index += 1
        }

        return .codex
    }

    private static func rawSourceString(arguments: [String]) -> String? {
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--source", index + 1 < arguments.count {
                return arguments[index + 1]
            }

            index += 1
        }

        return nil
    }
}
