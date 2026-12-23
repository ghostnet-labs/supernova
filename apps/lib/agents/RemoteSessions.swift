import CryptoKit
import Foundation

struct SessionEndpoint: Hashable {
    let source: SessionSource
    var host = ""
    var label: String { host.isEmpty ? source.rawValue : "\(host) · \(source.rawValue)" }
}

extension CodexSession {
    var endpoint: SessionEndpoint { SessionEndpoint(source: source, host: sshHost) }
}

enum RemoteSessions {
    static func hosts(_ text: String) throws -> [String] {
        let hosts = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        for host in hosts {
            guard host.count <= 253, host.range(of: "^[A-Za-z0-9][A-Za-z0-9._@-]*$", options: .regularExpression) != nil else {
                throw ProviderError("Enter SSH host aliases or user@hostname, without options or shell commands.")
            }
        }
        return Array(Set(hosts)).sorted()
    }

    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func arguments(host: String, command: String, interactive: Bool = false) -> [String] {
        [interactive ? "-tt" : "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oConnectTimeout=10",
         "-oServerAliveInterval=15", "-oServerAliveCountMax=2", "-oClearAllForwardings=yes", "--", host, command]
    }

    // Send our matching reader in memory. The host needs only Python 3; no checkout,
    // installation, login-shell output, or remote code version is involved.
    static func bootstrap(source: SessionSource, interval: Int) throws -> (command: String, payload: Data) {
        let script = try source.commandURL().resolvingSymlinksInPath()
        let modules = script.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("apps/agent-workspace")
        let payload = try JSONSerialization.data(withJSONObject: [
            "script": String(contentsOf: script, encoding: .utf8),
            "modules": Dictionary(uniqueKeysWithValues: ["session_stream", "mac_processes"].map {
                ($0, try String(contentsOf: modules.appendingPathComponent($0 + ".py"), encoding: .utf8))
            })
        ] as [String: Any])
        let code = """
        import json, os, sys, types
        if sys.version_info < (3, 10): raise SystemExit('Remote sessions require Python 3.10 or newer')
        remaining = int(sys.argv[1])
        chunks = []
        while remaining:
            chunk = os.read(0, min(remaining, 65536))
            if not chunk: raise SystemExit('Incomplete session reader')
            chunks.append(chunk)
            remaining -= len(chunk)
        payload = json.loads(b''.join(chunks))
        for name, source in payload['modules'].items():
            if name == 'mac_processes' and sys.platform != 'darwin': continue
            module = sys.modules[name] = types.ModuleType(name)
            exec(compile(source, f'<{name}>', 'exec'), module.__dict__)
        __file__ = '/agent-workspace/dotfiles/.bin/' + sys.argv[2]
        sys.argv = [__file__, '--stream-json', '--interval', sys.argv[3]]
        exec(compile(payload['script'], __file__, 'exec'), globals())
        """
        return ("exec python3 -u -c \(quote(code)) \(payload.count) \(quote(source.command)) \(interval)", payload)
    }

    static func cacheURL(_ directory: URL, id: String) -> URL {
        let name = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".jsonl")
    }

    static func terminalCommand(_ session: CodexSession, resume: Bool = false) throws -> String {
        guard try hosts(session.sshHost) == [session.sshHost], session.cwd.hasPrefix("/") else {
            throw ProviderError("The remote host or working directory is unavailable.")
        }
        let action: String
        if resume {
            guard UUID(uuidString: session.nativeID) != nil, !session.isLive, !session.stale else {
                throw ProviderError("Resume is available only for an inactive, connected remote session.")
            }
            action = "exec " + ([session.source.executable] + session.resumeArguments).map(quote).joined(separator: " ")
        } else if let live = session.live, !live.tmuxPane.isEmpty {
            let socket = live.tmuxSocket.isEmpty ? "" : " -S " + quote(live.tmuxSocket)
            action = "exec tmux\(socket) attach-session -t \(quote(live.tmuxPane))"
        } else if let live = session.live, !live.herdrPane.isEmpty {
            // ~/.config/herdr/sessions/NAME/herdr.sock, or ~/.config/herdr/herdr.sock for the default session.
            let folders = live.herdrSocket.split(separator: "/").dropLast()
            let name = folders.dropLast().last == "sessions" ? String(folders.last!) : "default"
            action = "{ HERDR_SOCKET_PATH=\(quote(live.herdrSocket)) herdr agent focus \(quote(live.herdrPane)) >/dev/null; exec herdr session attach \(quote(name)); }"
        } else {
            action = "exec \"${SHELL:-/bin/sh}\" -l"
        }
        return "exec /usr/bin/ssh " + arguments(host: session.sshHost,
            command: "cd -- \(quote(session.cwd)) && \(action)", interactive: true).map(quote).joined(separator: " ")
    }
}
