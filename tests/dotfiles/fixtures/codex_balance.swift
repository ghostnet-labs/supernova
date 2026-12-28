import Foundation

@main struct BalanceChecks {
    static func main() async throws {
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            if !value() { print("FAIL: " + message); exit(1) }
        }
        let account: [String: Any] = ["account": ["type": "chatgpt", "planType": "pro"]]
        let limits: [String: Any] = ["rateLimitsByLimitId": ["codex": [
            "primary": ["usedPercent": 23.4, "windowDurationMins": 300, "resetsAt": 2_000_000_000],
            "secondary": ["usedPercent": 101, "windowDurationMins": 10_080]]]]
        let snapshot = try BalanceSnapshot(account: account, rateLimits: limits, usage: nil)
        check(snapshot.meters.map(\.remainingPercent) == [77, 0] && snapshot.meters.map(\.usedPercent) == [23, 100],
              "round and clamp rolling limits, shown as the share used")
        check(snapshot.planName == "Pro", "read the plan")
        // What is left of the 5-hour and the weekly limit, and the seconds until each resets.
        func headline(_ hours: (left: Int, reset: Double), _ week: (left: Int, reset: Double), other: String = "secondary") -> String? {
            var readings = snapshot
            readings.meters = [("primary", hours), (other, week)].map {
                LimitMeter(id: $0, title: $0, remainingPercent: $1.left, resetsAt: Date().addingTimeInterval($1.reset), detail: "")
            }
            return readings.headline?.id
        }
        check(headline((77, 60), (26, 60)) == "primary", "the menu bar shows the 5-hour limit while no other is low")
        check(headline((96, 60), (0, 60)) == "secondary" && headline((77, 60), (25, 60)) == "secondary"
              && headline((20, 60), (10, 60)) == "secondary" && headline((10, 60), (20, 60)) == "primary",
              "the menu bar shows the limit closest to running out once one is low")
        check(headline((77, 60), (0, -60)) == "primary" && headline((0, -60), (20, 60)) == "secondary",
              "a limit that has reset since is no longer low")
        check(headline((77, 60), (0, 60), other: "credits") == "primary", "used-up credits say nothing about the plan")
        let credit: [String: Any] = ["rateLimits": ["individualLimit": ["limit": "1000", "used": "250.5"]]]
        let plain = try BalanceSnapshot(account: account, rateLimits: credit, usage: nil, creditUSD: nil)
        let priced = try BalanceSnapshot(account: account, rateLimits: credit, usage: nil, creditUSD: 0.5)
        check(plain.meters.first?.detail.contains("$") == false && priced.meters.first?.detail.contains("$") == true
              && priced.meters.first?.detail.contains("125.25") == true && priced.meters.first?.detail.contains("500") == true,
              "show Codex credits as dollars only with a price per credit")
        do {
            _ = try BalanceSnapshot(account: ["account": ["type": "apiKey"]], rateLimits: [:], usage: nil)
            check(false, "API key accounts must report unavailable plan limits")
        } catch {}
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1])
        let fake = scratch.appendingPathComponent("codex fixture")
        let script = """
        #!/usr/bin/env python3
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if request.get('id') == 1:
                result = {}
            elif request.get('id') == 2:
                result = {'rateLimits': {'primary': {'usedPercent': 40, 'windowDurationMins': 300}}}
            elif request.get('id') == 3:
                print(json.dumps({'id': 3, 'error': {'code': -32601, 'message': 'unknown method'}}), flush=True)
                continue
            elif request.get('id') == 4:
                result = {'account': {'type': 'chatgpt', 'planType': 'pro'}}
            else:
                continue
            print(json.dumps({'id': request['id'], 'result': result}), flush=True)
        """
        try script.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        setenv("CODEX_BIN", fake.path, 1)
        let fetched = try await CodexClient.fetch(timeout: .seconds(3))
        check(fetched.headline?.remainingPercent == 60 && fetched.monthTokens == nil, "optional usage failure must not hide available rate limits")
        let windows = ClaudeAccount(usage: [
            "five_hour": ["utilization": 42.4, "resets_at": "2030-01-01T05:00:00.123Z"],
            "seven_day": ["utilization": 101, "resets_at": "2030-01-07T00:00:00Z"],
            "seven_day_opus": NSNull(), "extra_usage": ["is_enabled": false]])
        check(windows.meters.map(\.id) == ["five_hour", "seven_day"] && windows.meters.map(\.usedPercent) == [42, 100]
              && windows.meters.allSatisfy { $0.resetsAt != nil },
              "decode Claude plan windows with either ISO 8601 form")
        for (status, body, expected) in [(401, "{}", "rejected"), (500, "{}", "HTTP 500"), (200, "not json", "HTTP 200")] {
            do {
                _ = try ClaudeAccountClient.account(status: status, data: Data(body.utf8), planName: nil)
                check(false, "HTTP \(status) with \(body) must fail")
            } catch {
                check(error.localizedDescription.contains(expected), "explain HTTP \(status) from the Claude usage endpoint")
            }
        }
        let replied = try ClaudeAccountClient.account(
            status: 200, data: Data(#"{"five_hour":{"utilization":10,"resets_at":null}}"#.utf8), planName: "Max")
        check(replied.meters.map(\.usedPercent) == [10] && replied.planName == "Max", "read a successful Claude usage reply")

        let credits = ClaudeAccount(usage: ["extra_usage": [
            "is_enabled": true, "monthly_limit": 50_000, "used_credits": 1234.0, "currency": "USD", "decimal_places": 2]])
        check(credits.meters.map(\.remainingPercent) == [97] && credits.meters[0].title == "Credits"
              && credits.meters[0].detail.contains("12.34") && credits.limitReached == nil
              && credits.meters[0].resetsAt == Calendar.current.dateInterval(of: .month, for: Date())?.end,
              "decode Claude usage credits from minor units with a monthly reset")
        let spent = ClaudeAccount(usage: ["extra_usage": [
            "is_enabled": true, "monthly_limit": 100, "used_credits": 120, "spend_limit_reached": true]])
        check(spent.meters.map(\.remainingPercent) == [0] && spent.limitReached != nil, "report a reached Claude spend limit")
        check(ClaudeAccount(usage: ["extra_usage": ["is_enabled": false, "monthly_limit": 100, "used_credits": 1]]).meters.isEmpty,
              "disabled Claude usage credits add no meter")
        do {
            _ = try ClaudeAccountClient.login(from: Data(#"{"claudeAiOauth":{"accessToken":"t","expiresAt":1000}}"#.utf8))
            check(false, "an expired Claude Code login must not be used")
        } catch is ClaudeAccountClient.ExpiredLogin {}
        let login = try ClaudeAccountClient.login(
            from: Data(#"{"claudeAiOauth":{"accessToken":"t","expiresAt":4102444800000,"subscriptionType":"enterprise"}}"#.utf8))
        check(login.planName == "Enterprise", "read the Claude plan from the login")

        var reads = 0
        var renewals = 0
        let renewed = try ClaudeAccountClient.currentLogin(read: {
            reads += 1
            if reads == 1 { throw ClaudeAccountClient.ExpiredLogin() }
            return login
        }, renew: { renewals += 1; return true }, now: Date(timeIntervalSince1970: 1_000_000))
        check(renewed.accessToken == "t" && reads == 2 && renewals == 1,
              "have Claude Code renew an expired login once, then read it again")
        do {
            _ = try ClaudeAccountClient.currentLogin(read: { throw ClaudeAccountClient.ExpiredLogin() },
                                                     renew: { renewals += 1; return true },
                                                     now: Date(timeIntervalSince1970: 1_000_060))
            check(false, "a login Claude Code just failed to renew must stay expired")
        } catch is ClaudeAccountClient.ExpiredLogin {}
        check(renewals == 1, "ask Claude Code to renew its login at most every 15 minutes")
        let fakeClaude = scratch.appendingPathComponent("claude fixture")
        let claudeArguments = scratch.appendingPathComponent("claude-arguments")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(claudeArguments.path)'\n".write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeClaude.path)
        setenv("CLAUDE_BIN", fakeClaude.path, 1)
        check(ClaudeAccountClient.renewLogin()
              && (try? String(contentsOf: claudeArguments, encoding: .utf8)) == "-p\n/usage\n--no-session-persistence\n",
              "renew the login with Claude Code's local /usage command, which makes no model request")

        try await checkNetworkReturn(scratch: scratch, codex: fake, login: login)

        let projects = scratch.appendingPathComponent("projects")
        let subagents = projects.appendingPathComponent("demo/session/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        let stamps = ISO8601DateFormatter()
        stamps.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func response(_ id: String, _ output: Int, at time: Date = Date()) -> String {
            #"{"type":"assistant","timestamp":"\#(stamps.string(from: time))","requestId":"req_\#(id)","message":{"id":"msg_\#(id)","usage":{"input_tokens":10,"cache_creation_input_tokens":20,"cache_read_input_tokens":30,"output_tokens":\#(output)}}}"#
        }
        let user = #"{"type":"user","timestamp":"\#(stamps.string(from: Date()))","message":{"content":"usage"}}"#
        let old = response("old", 1, at: Date().addingTimeInterval(-60 * 86_400))
        try [response("a", 10), response("a", 40), user, old].joined(separator: "\n")
            .write(to: projects.appendingPathComponent("demo/session.jsonl"), atomically: true, encoding: .utf8)
        try response("b", 5).write(to: subagents.appendingPathComponent("agent.jsonl"), atomically: true, encoding: .utf8)
        // Saved days from deleted transcripts, and /stats activity two days ago.
        let calendar = Calendar.current
        let dayKeys = DateFormatter()
        dayKeys.locale = Locale(identifier: "en_US_POSIX")
        dayKeys.dateFormat = "yyyy-MM-dd"
        func day(_ offset: Int) -> String { dayKeys.string(from: calendar.date(byAdding: .day, value: offset, to: Date())!) }
        let history = scratch.appendingPathComponent("support/claude-daily-tokens.json")
        try FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"\#(day(-10))":1000,"\#(day(-1))":50}"#.utf8).write(to: history)
        let stats = scratch.appendingPathComponent("stats-cache.json")
        try Data(#"{"dailyActivity":[{"date":"\#(day(-2))","messageCount":3},{"date":"\#(day(-4))","messageCount":0}]}"#.utf8)
            .write(to: stats)
        let monthStart = dayKeys.string(from: calendar.dateInterval(of: .month, for: Date())!.start)
        let month = [(-10, 1000), (-1, 50), (0, 165)].filter { day($0.0) >= monthStart }.reduce(0) { $0 + $1.1 }
        let log = ClaudeUsageLog(root: projects, historyURL: history, statsURL: stats)
        for pass in ["first", "cached"] {
            let usage = log.scan()
            check(usage?.recentDays.count == BalanceSnapshot.chartDays && usage?.recentDays.last?.tokens == 165
                  && usage?.monthTokens == month && usage?.streakDays == 3,
                  "\(pass) Claude scan counts each streamed response once, adds saved days, and extends the streak with /stats activity")
        }
        // The subagent's transcript grows by a rest of a line and two whole ones, then is replaced by a longer file.
        let growing = subagents.appendingPathComponent("agent.jsonl")
        let handle = try FileHandle(forWritingTo: growing)
        try handle.seekToEnd()
        let next = response("c", 40)
        try handle.write(contentsOf: Data(("\n" + next.prefix(60)).utf8))
        check(log.scan()?.recentDays.last?.tokens == 165, "a half-written response must not count yet")
        try handle.write(contentsOf: Data((next.dropFirst(60) + "\n" + response("c", 90) + "\n").utf8))
        try handle.close()
        check(log.scan()?.recentDays.last?.tokens == 315, "added responses count once, with the last copy winning")
        try (0..<9).map { response("new\($0)", 40) }.joined(separator: "\n").write(to: growing, atomically: true, encoding: .utf8)
        check(log.scan()?.recentDays.last?.tokens == 1000, "a replaced transcript is counted from its start")
        // Last touched three days ago, so the saved days already cover it.
        let idle = projects.appendingPathComponent("demo/idle.jsonl")
        try response("idle", 40, at: Date().addingTimeInterval(-3 * 86_400)).write(to: idle, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 86_400)], ofItemAtPath: idle.path)
        func idleDay(_ url: URL) -> Int? { ClaudeUsageLog(root: projects, historyURL: url, statsURL: stats).scan()?.recentDays.dropLast(3).last?.tokens }
        check(idleDay(history) == 0, "a transcript older than the saved days is not read again")
        check(idleDay(scratch.appendingPathComponent("support/none.json")) == 100, "with no saved days, every transcript is read")
        // Reading the first line again after a restart would count its new number too.
        let restarted = scratch.appendingPathComponent("restart/claude-daily-tokens.json")
        func today() -> Int? { ClaudeUsageLog(root: projects, historyURL: restarted, statsURL: stats).scan()?.recentDays.last?.tokens }
        check(today() == 1000, "a new installation counts every transcript")
        let whole = try String(contentsOf: growing, encoding: .utf8)
        try (whole.replacingOccurrences(of: response("new0", 40), with: response("new0", 90)) + "\n" + response("d", 40) + "\n")
            .write(to: growing, atomically: true, encoding: .utf8)
        check(today() == 1100, "a restarted app reads only what was added to a transcript")
        try FileManager.default.removeItem(at: projects)
        let saved = ClaudeUsageLog(root: projects, historyURL: history, statsURL: stats).scan()
        check(saved?.recentDays.last?.tokens == 1000 && saved?.monthTokens == month + 835,
              "saved Claude days still count after Claude Code deletes their transcripts")
        // The next launch shows these before it has asked for new ones.
        let readings = scratch.appendingPathComponent("support/last-readings.json"), now = Date()
        func meter(_ id: String, _ reset: TimeInterval?) -> LimitMeter {
            LimitMeter(id: id, title: id, remainingPercent: 40, resetsAt: reset.map(now.addingTimeInterval), detail: "")
        }
        var last = snapshot
        last.meters = [meter("primary", -60), meter("secondary", 3600), meter("credits", nil)]
        try SavedReadings(codex: last, claude: ClaudeAccount(usage: [:], planName: "Max"), claudeUsage: saved).save(to: readings)
        let restored = SavedReadings.load(from: readings)
        check(restored.codex?.meters.map { $0.usedText(at: now) } == ["--", "60%", "60%"] && restored.codex?.headline?.id == "primary",
              "a limit that has reset since shows no percentage, nor another limit's")
        check(restored.codex?.fetchedAt == last.fetchedAt && restored.claude?.planName == "Max" && restored.claudeUsage?.monthTokens == saved?.monthTokens,
              "the last readings survive a restart")
        check(SavedReadings.load(from: scratch.appendingPathComponent("none.json")).codex == nil, "a first launch has no readings")
        print("PASS: Codex Balance RPC, optional usage errors, account types, limit windows, Claude plan windows and credits, login renewal, network returns, and token logs")
    }

    // What failed without a network is repeated when it comes back, also when that is while the refresh runs.
    @MainActor static func checkNetworkReturn(scratch: URL, codex: URL, login: ClaudeAccountClient.Login) async throws {
        signal(SIGPIPE, SIG_IGN) // As the app does, for a codex that exits early.
        let folder = scratch.appendingPathComponent("network")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Without a network the first time.
        let flaky = folder.appendingPathComponent("codex")
        try "#!/bin/sh\n[ -e '\(folder.path)/tried' ] && exec '\(codex.path)'\ntouch '\(folder.path)/tried'\n"
            .write(to: flaky, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: flaky.path)
        setenv("CODEX_BIN", flaky.path, 1)
        defer { setenv("CODEX_BIN", codex.path, 1) }
        var tries = 0, renewals = 0
        let model = BalanceModel(fetchClaude: {
            tries += 1
            try await Task.sleep(for: .milliseconds(20))
            // The login expired overnight, and Claude Code needs the network to renew it.
            _ = try ClaudeAccountClient.currentLogin(read: {
                if renewals < 2 { throw ClaudeAccountClient.ExpiredLogin() }
                return login
            }, renew: { renewals += 1; return true })
            return ClaudeAccount(usage: [:])
        }, claudeLog: ClaudeUsageLog(root: folder, historyURL: folder.appendingPathComponent("tokens.json"), statsURL: folder.appendingPathComponent("stats.json")),
           savedURL: folder.appendingPathComponent("last-readings.json"))
        var read: Date?
        for _ in 0..<2 {
            model.networkIsBack()
            for _ in 0..<500 where model.snapshot == nil || model.claudeAccount == nil { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(50))
            guard let snapshot = model.snapshot, read == nil || read == snapshot.fetchedAt, model.errorMessage == nil, model.claudeAccount != nil, model.claudeError == nil, tries == 2,
                  !model.isRefreshing, !model.isRefreshingClaude else {
                print("FAIL: repeat once what failed without a network, and nothing that worked: \(tries) Claude tries, \(model.errorMessage ?? "no Codex error")")
                exit(1)
            }
            read = snapshot.fetchedAt
        }
    }
}
