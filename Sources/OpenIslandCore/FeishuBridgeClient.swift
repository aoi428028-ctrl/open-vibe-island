import Darwin
import Foundation

/// Talks to the `feishu-bridged` daemon shipped by the `vibe-island-feishu` tool over its
/// Unix-domain socket, using that daemon's NDJSON line protocol.
///
/// Purpose: when a Claude `permissionRequest` popup goes unanswered locally, the daemon
/// escalates it to the user's Feishu private chat and returns the button verdict. Open
/// Island races this against its own local popup so an approval can come from either place.
///
/// No Feishu credentials live here — the already-running daemon owns the App ID / secret /
/// open_id and the long-lived WebSocket. We only speak to its local socket.
///
/// Protocol (one JSON object per line):
///   → request   {v,id,kind:"request",source,event,payload,local_timeout_ms,hook_timeout_ms}
///   ← ack       {kind:"ack"}                          (immediate)
///   ← decision  {kind:"decision",data:<claude stdout JSON>}   (after escalation + click)
///   ← cancel    {kind:"cancel",reason:...}            (feishu timeout / user chose local)
///   → cancel    {id,kind:"cancel",reason:"local_resolved"}    (we resolved locally first)
public final class FeishuBridgeClient: @unchecked Sendable {
    public enum Outcome: Equatable {
        /// Raw JSON bytes (with trailing newline) ready to write to the hook's stdout.
        case decision(Data)
        /// Daemon gave up on the Feishu path; keep waiting on the local popup.
        case cancelled
        /// Daemon unreachable or protocol error; behave as if Feishu isn't there.
        case unavailable
    }

    private let socketURL: URL
    private let requestID = UUID().uuidString

    /// Returns nil when the daemon socket is absent, i.e. Feishu forwarding isn't set up.
    /// Callers should fall back to the local-only path in that case.
    public init?(socketURL: URL? = nil) {
        guard let url = socketURL ?? FeishuBridgeClient.resolveSocketURL() else {
            return nil
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        self.socketURL = url
    }

    // MARK: - Configuration

    /// Resolve the daemon socket: env override → config.toml `sock_path` → default location.
    static func resolveSocketURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        if let path = environment["VIBE_ISLAND_FEISHU_SOCKET"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        if let configured = configString("sock_path", home: home), !configured.isEmpty {
            return URL(fileURLWithPath: configured)
        }
        return home.appendingPathComponent(".vibe-island-feishu/run.sock")
    }

    /// Local timeout (ms) before the daemon escalates to Feishu. Honors the daemon's own
    /// config so both sides agree; defaults to 30s.
    public static func localTimeoutMs(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Int {
        if let raw = configString("local_timeout_ms", home: home), let value = Int(raw), value > 0 {
            return value
        }
        return 30_000
    }

    /// Minimal line scanner for the daemon's `config.toml` (`key = value` / `key = "value"`).
    /// Avoids pulling in a TOML dependency for two scalar reads.
    private static func configString(
        _ key: String,
        home: URL
    ) -> String? {
        let configURL = home.appendingPathComponent(".config/vibe-island-feishu/config.toml")
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else {
            return nil
        }
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(key) else { continue }
            guard let equals = line.firstIndex(of: "=") else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            return value
        }
        return nil
    }

    // MARK: - Request / response

    /// Blocking: send the request and wait for the daemon's verdict. `rawPayload` MUST be the
    /// original Claude hook stdin bytes so the Feishu card renders the real tool/command/plan.
    public func awaitDecision(
        rawPayload: Data,
        source: String,
        event: String,
        localTimeoutMs: Int,
        hookTimeoutMs: Int
    ) -> Outcome {
        guard let fileDescriptor = connect() else {
            return .unavailable
        }
        defer { close(fileDescriptor) }

        guard let request = encodeRequest(
            rawPayload: rawPayload,
            source: source,
            event: event,
            localTimeoutMs: localTimeoutMs,
            hookTimeoutMs: hookTimeoutMs
        ) else {
            return .unavailable
        }
        do {
            try writeAll(request, to: fileDescriptor)
        } catch {
            return .unavailable
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8_192)
        while true {
            let bytesRead = read(fileDescriptor, &chunk, chunk.count)
            if bytesRead > 0 {
                buffer.append(chunk, count: bytesRead)
                while let line = takeLine(&buffer) {
                    switch classify(line) {
                    case let .decision(data):
                        return .decision(data)
                    case .cancel:
                        return .cancelled
                    case .other:
                        continue
                    }
                }
                continue
            }
            if bytesRead == 0 {
                return .unavailable // EOF: daemon closed the connection
            }
            if errno == EINTR {
                continue
            }
            return .unavailable
        }
    }

    /// Best-effort: tell the daemon the request was resolved locally so it stops the escalation
    /// timer / finalizes the Feishu card as "已在本地处理" instead of letting it linger.
    public func notifyLocalResolved() {
        guard let fileDescriptor = connect() else {
            return
        }
        defer { close(fileDescriptor) }
        let message: [String: Any] = [
            "v": 1,
            "id": requestID,
            "kind": "cancel",
            "reason": "local_resolved",
        ]
        guard var line = try? JSONSerialization.data(withJSONObject: message) else {
            return
        }
        line.append(0x0A)
        _ = try? writeAll(line, to: fileDescriptor)
    }

    // MARK: - Internals

    private func connect() -> Int32? {
        let fileDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fileDescriptor != -1 else {
            return nil
        }
        do {
            try disableSocketSigPipe(fileDescriptor)
            try withUnixSocketAddress(path: socketURL.path) { address, length in
                guard Darwin.connect(fileDescriptor, address, length) != -1 else {
                    throw BridgeTransportError.systemCallFailed("connect", errno)
                }
            }
            return fileDescriptor
        } catch {
            close(fileDescriptor)
            return nil
        }
    }

    private func encodeRequest(
        rawPayload: Data,
        source: String,
        event: String,
        localTimeoutMs: Int,
        hookTimeoutMs: Int
    ) -> Data? {
        // Embed the original payload as a JSON value (not a string) so the daemon's card
        // renderer sees the authentic Claude hook fields.
        let payloadValue = (try? JSONSerialization.jsonObject(
            with: rawPayload,
            options: [.fragmentsAllowed]
        )) ?? NSNull()

        let message: [String: Any] = [
            "v": 1,
            "id": requestID,
            "kind": "request",
            "source": source,
            "event": event,
            "payload": payloadValue,
            "local_timeout_ms": localTimeoutMs,
            "hook_timeout_ms": hookTimeoutMs,
        ]
        guard var line = try? JSONSerialization.data(withJSONObject: message) else {
            return nil
        }
        line.append(0x0A)
        return line
    }

    private enum Classified {
        case decision(Data)
        case cancel
        case other
    }

    private func classify(_ line: Data) -> Classified {
        guard
            let object = try? JSONSerialization.jsonObject(with: line),
            let dictionary = object as? [String: Any],
            let kind = dictionary["kind"] as? String
        else {
            return .other
        }
        switch kind {
        case "decision":
            guard
                let payload = dictionary["data"],
                var data = try? JSONSerialization.data(withJSONObject: payload)
            else {
                return .other
            }
            data.append(0x0A)
            return .decision(data)
        case "cancel":
            return .cancel
        default:
            return .other
        }
    }

    private func takeLine(_ buffer: inout Data) -> Data? {
        guard let newline = buffer.firstIndex(of: 0x0A) else {
            return nil
        }
        let line = buffer.subdata(in: buffer.startIndex..<newline)
        buffer.removeSubrange(buffer.startIndex...newline)
        if line.isEmpty {
            return takeLine(&buffer)
        }
        return line
    }
}
