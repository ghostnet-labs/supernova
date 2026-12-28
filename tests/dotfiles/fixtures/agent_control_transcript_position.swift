import AppKit
import SwiftUI

// Open live and closed sessions in the real conversation view, off screen, and check
// that each one lands on its latest message after loading. A long one opens from its end and
// loads the rest when they scroll up, keeping their place, or search, showing the first match.
@main struct TranscriptPositionChecks {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        var failures = 0
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1])
        let transcript = scratch.appendingPathComponent("conversation.jsonl")
        var data = Data()
        for turn in 0..<40 {
            for (role, kind) in [("user", "input_text"), ("assistant", "output_text")] {
                let text = (0..<4).map { "Turn \(turn) \(role) paragraph \($0): keep the transcript long enough to scroll." }.joined(separator: "\n\n")
                let record: [String: Any] = ["type": "response_item", "timestamp": "2026-10-07T12:00:00.000Z",
                    "payload": ["type": "message", "role": role, "content": [["type": kind, "text": text]]]]
                data.append(try JSONSerialization.data(withJSONObject: record))
                data.append(10)
            }
        }
        try data.write(to: transcript)
        // A full path keeps the settings in the test's own folder, not in ~/Library/Preferences.
        let suite = scratch.path + "/settings"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: "CodexSessions.notifications")
        defaults.set(true, forKey: "AgentControlCenter.importedCodexSessions")
        defer { defaults.removePersistentDomain(forName: suite) }
        for live in [false, true] {
            let store = SessionStore(startProviders: false, defaults: defaults)
            var row: [String: Any] = ["session_id": "s", "root_session_id": "s", "thread_source": "user", "transcript_path": transcript.path,
                "cwd": scratch.path, "title": "Position", "status": live ? "WAITING" : "CLOSED", "liveness": live ? "OPEN" : "CLOSED",
                "last_activity": 1791384000, "started_at": 1791384000, "file_bytes": data.count]
            if live { row["live_pid"] = 1 }
            store.applyProvider(try ProviderSnapshot.decode(JSONSerialization.data(withJSONObject: ["version": 1, "provider": "codex",
                "health": "ok", "sessions": [row], "active_subagents": []]), source: .codex), baseline: true)
            store.applyProvider(ProviderSnapshot(source: .claude, health: .unavailable, error: nil, sessions: [], subagents: []), baseline: true)
            store.setBrowserVisible(true)
            store.choose("s")
            let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: SessionDetailView(store: store, session: store.sessions[0]))
            window.alphaValue = 0; window.ignoresMouseEvents = true // never shown to the person logged in
            window.orderFrontRegardless()
            func transcriptScroll(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.frame.height { return scroll }
                return view.subviews.lazy.compactMap(transcriptScroll).first
            }
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline && (store.isLoadingTranscript || store.messages.count < 80) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            let label = live ? "live" : "closed"
            if let scroll = transcriptScroll(window.contentView!), let document = scroll.documentView {
                let visible = scroll.documentVisibleRect
                let distance = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
                if distance > 1 { failures += 1; print("FAIL: \(label) session opens \(Int(distance)) points above its latest message") }
            } else {
                failures += 1; print("FAIL: \(label) session shows no scrollable transcript (\(store.messages.count) messages)")
            }
            window.orderOut(nil)
            store.stop()
        }
        func check(_ condition: Bool, _ label: String) { if !condition { failures += 1; print("FAIL: \(label)") } }
        // Tool output makes this transcript several times longer than what opens first.
        let long = scratch.appendingPathComponent("long.jsonl")
        var lines = Data()
        func add(_ record: [String: Any]) throws { lines.append(try JSONSerialization.data(withJSONObject: record)); lines.append(10) }
        func addTurn(_ turn: Int, padding: Int) throws {
            let time = "2026-10-07T12:00:00.000Z"
            try add(["type": "user", "uuid": "u\(turn)", "timestamp": time, "message": ["role": "user", "content": "Question \(turn)"]])
            try add(["type": "assistant", "uuid": "t\(turn)", "timestamp": time, "message": ["role": "assistant",
                "content": [["type": "tool_use", "id": "c\(turn)", "name": "Bash", "input": ["command": "ls"]]]]])
            try add(["type": "user", "uuid": "r\(turn)", "timestamp": time, "message": ["role": "user",
                "content": [["type": "tool_result", "tool_use_id": "c\(turn)", "content": String(repeating: "x", count: padding)]]]])
            try add(["type": "assistant", "uuid": "a\(turn)", "timestamp": time, "message": ["role": "assistant", "stop_reason": "end_turn",
                "content": [["type": "text", "text": "Answer \(turn)\n\nA second paragraph."]]]])
        }
        for turn in 0..<120 { try addTurn(turn, padding: 100_000) }
        try lines.write(to: long)
        var whole = TimelineBuilder(), expected: [TranscriptMessage] = [], offset: UInt64 = 0, more = true
        while more {
            let chunk = ClaudeData.readTranscript(long, from: offset, activity: &whole)
            expected += chunk.messages; offset = chunk.nextOffset; more = chunk.hasMore
        }
        for searching in [false, true] {
            let store = SessionStore(startProviders: false, defaults: defaults)
            func publish(bytes: Int) throws {
                store.applyProvider(try ProviderSnapshot.decode(JSONSerialization.data(withJSONObject: ["version": 1, "provider": "claude", "health": "ok",
                    "sessions": [["session_id": "l", "root_session_id": "l", "thread_source": "user", "transcript_path": long.path, "cwd": scratch.path,
                        "title": "Long", "status": "CLOSED", "liveness": "CLOSED", "last_activity": 1791384000 + bytes, "started_at": 1791384000,
                        "file_bytes": bytes]], "active_subagents": []]), source: .claude), baseline: true)
            }
            try publish(bytes: lines.count)
            store.applyProvider(ProviderSnapshot(source: .codex, health: .unavailable, error: nil, sessions: [], subagents: []), baseline: true)
            store.setBrowserVisible(true)
            store.choose(store.sessions[0].id)
            let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: SessionDetailView(store: store, session: store.sessions[0]))
            window.alphaValue = 0; window.ignoresMouseEvents = true // never shown to the person logged in
            window.orderFrontRegardless()
            func settle() {
                let deadline = Date().addingTimeInterval(20)
                repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.5)) } while Date() < deadline && store.isLoadingTranscript
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            }
            settle()
            check(store.hasEarlierMessages && store.messages.last?.id == expected.last?.id && store.messages.count < expected.count,
                  "a long session opens with only its latest messages (\(store.messages.count) of \(expected.count))")
            func scrollView(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.frame.height { return scroll }
                return view.subviews.lazy.compactMap(scrollView).first
            }
            guard let scroll = scrollView(window.contentView!), let document = scroll.documentView else { check(false, "a long session scrolls"); continue }
            func fromBottom() -> CGFloat { document.bounds.maxY - scroll.documentVisibleRect.maxY }
            check(fromBottom() <= 1, "a long session opens at its latest message")
            // Search opens halfway up; scrolling goes on until the messages shown first run out.
            let center = NotificationCenter.default
            center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            var top = scroll.documentVisibleRect.minY
            let target = searching ? top / 2 : 100
            while top > target {
                top = max(target, top - 300)
                document.scroll(NSPoint(x: 0, y: top))
                center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                if store.isLoadingTranscript { break }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            let distance = fromBottom(), height = document.bounds.height, shown = store.messages.count
            if searching { store.transcriptQuery = "Answer 1" }
            settle()
            check(store.messages.count > shown && document.bounds.height > height * 2, "earlier messages load by \(searching ? "searching" : "scrolling up")")
            if !searching {
                check(abs(fromBottom() - distance) < height / 4, "loading earlier messages keeps the reader's place (\(Int(distance)) then \(Int(fromBottom())) points from the end)")
            } else {
                // Turn 1 is the first match, and only the whole conversation has it.
                check(scroll.documentVisibleRect.minY < 1_000, "search shows the first match (\(Int(scroll.documentVisibleRect.minY)) points from the start)")
                check(store.messages.map(\.id) == expected.map(\.id) && !store.hasEarlierMessages, "search covers the whole conversation")
                check(store.activity.map(\.id) == whole.events.map(\.id) && store.activity.map(\.outputOffset) == whole.events.map(\.outputOffset),
                      "a session read in steps matches one read whole")
                try addTurn(120, padding: 10)
                try lines.write(to: long)
                try publish(bytes: lines.count)
                settle()
                check(store.messages.last?.text.hasPrefix("Answer 120") == true, "new messages still arrive")
            }
            window.orderOut(nil)
            store.stop()
        }
        // Going back to a conversation shows it at once, then what was added since. One rewritten meanwhile is read again.
        do {
            let store = SessionStore(startProviders: false, defaults: defaults)
            func write(_ id: String, turns: Range<Int>) throws {
                lines = Data()
                for turn in turns { try addTurn(turn, padding: 10) }
                try lines.write(to: scratch.appendingPathComponent(id + ".jsonl"), options: .atomic)
            }
            func publish(identity: String = "1") throws {
                let rows = try ["x", "y"].map { id -> [String: Any] in
                    let file = scratch.appendingPathComponent(id + ".jsonl"), bytes = try Data(contentsOf: file).count
                    return ["session_id": id, "root_session_id": id, "thread_source": "user", "transcript_path": file.path, "cwd": scratch.path,
                            "title": id, "status": "CLOSED", "liveness": "CLOSED", "last_activity": 1791384000 + bytes, "started_at": 1791384000,
                            "file_bytes": bytes, "file_identity": id + identity]
                }
                store.applyProvider(try ProviderSnapshot.decode(JSONSerialization.data(withJSONObject: ["version": 1, "provider": "claude",
                    "health": "ok", "sessions": rows, "active_subagents": []]), source: .claude), baseline: true)
            }
            func load() {
                let deadline = Date().addingTimeInterval(20)
                repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } while Date() < deadline && store.isLoadingTranscript
            }
            try write("x", turns: 0..<40); try write("y", turns: 40..<80); try publish()
            store.setBrowserVisible(true)
            store.choose("claude:x"); load()
            store.choose("claude:y"); load()
            check(store.messages.first?.text == "Question 40", "another conversation replaces the one shown")
            try write("x", turns: 0..<41); try publish()
            store.choose("claude:x")
            check(store.messages.count == 80 && store.activity.count == 120, "going back to a conversation shows it at once")
            load()
            check(store.messages.count == 82 && store.messages.last?.text.hasPrefix("Answer 40") == true && store.activity.count == 123,
                  "going back to a conversation adds what is new")
            store.setBrowserVisible(false)
            check(store.messages.isEmpty, "a hidden conversation is cleared")
            try write("x", turns: 100..<145); try publish(identity: "2")
            store.setBrowserVisible(true)
            check(store.messages.isEmpty, "a rewritten conversation isn't shown as it was")
            load()
            check(store.messages.count == 90 && store.messages.first?.text == "Question 100", "a rewritten conversation is read again")
            store.stop()
        }
        print("Transcript position checks: \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
