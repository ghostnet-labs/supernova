import Foundation

@main struct DoctorChecks {
    @MainActor static func main() async throws {
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            if !value() { print("FAIL: " + message); exit(1) }
        }
        let report = """
        ✗  Dependencies — 2 failure(s), 1 warning(s), 1 manual follow-up(s)
           missing first tool
           missing second tool
           old optional tool
           Manual follow-up:
           sign in manually
        !  Paths — 2 warning(s), 0 manual follow-up(s)
           first path
           second path
        ✓  Work Environment

        [SUMMARY] 2 failure(s), 3 warning(s), 1 manual follow-up(s)
        """
        let rows = SetupFinding.parse(report)
        let snapshot = SetupSnapshot(raw: report, checkedAt: Date())
        check(rows.count == 3 && rows[0].details.count == 5, "retain report details without turning the summary into a finding")
        check(rows.map(\.title) == ["Dependencies — 2 failures, 1 warning, 1 manual follow-up", "Paths — 2 warnings", "Work Environment"], "count in plain words")
        check(snapshot.failures == 2 && snapshot.warnings == 3, "count findings rather than failing groups")
        check(!snapshot.healthy, "failing report is unhealthy")
        let baseline = Set(rows.flatMap { $0.problemIDs })
        check(baseline.count == 5, "manual follow-up is not a new failure")
        let changed = report.replacingOccurrences(of: "missing second tool", with: "missing third tool")
        let next = SetupSnapshot(raw: changed, checkedAt: Date())
        let delta = next.changes(from: baseline)
        check(delta.newProblems == ["Setup|missing third tool"] && delta.fixed == ["Setup|missing second tool"], "track individual changes within a group")
        let legacy = SetupFinding.parse("── Tools\n✗ Missing tool\n! Old tool\n✓ Ready")
        let old = SetupSnapshot(raw: "── Tools\n✗ Missing tool\n! Old tool\n✓ Ready", checkedAt: Date())
        check(old.failures == 1 && old.warnings == 1 && legacy[0].section == "Tools", "keep legacy marker reports supported")

        let plist = try PropertyListSerialization.data(fromPropertyList: snapshot.saved, format: .binary, options: 0)
        let restored = SetupSnapshot(saved: try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        check(restored?.findings == rows && restored?.checkedAt == snapshot.checkedAt, "show the last report at the next launch")
        check(SetupSnapshot(saved: nil) == nil, "a first launch has no report")

        let scratch = URL(fileURLWithPath: CommandLine.arguments[1])
        let directory = scratch.appendingPathComponent("project's directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let shell = scratch.appendingPathComponent("shell's path")
        try FileManager.default.createSymbolicLink(at: shell, withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        let command = "printf '%s\\n' \"$PWD\" 'a b' '$(literal)' \"x'y\""
        let arguments = GhosttyLaunch.arguments(directory: directory.path, command: command, shell: shell.path)
        check(arguments.prefix(4) == ["-na", "Ghostty.app", "--args", "--window-save-state=never"], "disable saved-window replay")
        check(arguments.contains("--working-directory=" + directory.path), "set terminal directory")
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", String(arguments.last!.dropFirst("--initial-command=".count))]
        process.currentDirectoryURL = scratch
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let lines = text.split(separator: "\n").map(String.init)
        check(process.terminationStatus == 0 && lines.count == 4, "execute quoted command")
        check(URL(fileURLWithPath: lines[0]).resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path, "launch in the requested directory")
        check(Array(lines.dropFirst()) == ["a b", "$(literal)", "x'y"], "preserve literal arguments")

        // The model with a setup.sh of its own and the PATH that Finder gives an app.
        setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin", 1)
        setenv("SETUP_DOCTOR_SETUP_SH", directory.path + "/setup.sh", 1)
        func write(_ text: String, to name: String) throws {
            try text.write(toFile: directory.path + "/" + name, atomically: false, encoding: .utf8)
        }
        func calls() throws -> [String] {
            try String(contentsOfFile: directory.path + "/calls", encoding: .utf8).split(separator: "\n").map(String.init)
        }
        try write("#!/bin/sh\necho \"$1 $PATH\" >>calls\n[ \"$1\" = --check ] && cat report\n", to: "setup.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path + "/setup.sh")
        try write("✗  Tools — 1 failure(s), 0 warning(s)\n   missing tool\n!  Paths — 1 warning(s)\n   first path\n✓  Claude\n", to: "report")
        // A full path keeps the settings in the test's own folder, not in ~/Library/Preferences.
        let model = DoctorModel(defaults: UserDefaults(suiteName: scratch.path + "/settings")!)
        func finish() async throws { while model.running { try await Task.sleep(for: .milliseconds(10)) } }
        func fixed() -> [String] { model.visibleFindings.filter { model.recovered.contains($0.subject) }.map(\.title) }
        try await finish()
        check(model.snapshot?.failures == 1 && fixed().isEmpty, "nothing is fixed at the first check")
        let path = "--check \(directory.path)/dotfiles/.bin:\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:"
        let first = try calls()
        check(first.count == 1 && first[0].hasPrefix(path) && first[0].hasSuffix(":/usr/bin:/bin:/usr/sbin:/sbin"), "setup finds the tools when Finder opens the app")

        model.becameActive()
        check(!model.running, "coming back checks nothing before a fix")
        model.fixStarted = true
        try write("✓  Tools\n!  Paths — 1 warning(s)\n   first path\n✓  Claude\n", to: "report")
        model.becameActive()
        model.becameActive()
        try await finish()
        check(try! calls().count == 2, "coming back from a fix checks once")
        check(fixed() == ["Tools"], "the row whose problem went away is the fixed one")
        try write("✓  Tools\n•  Paths — 1 manual follow-up(s)\n✓  Claude\n", to: "report")
        model.becameActive()
        try await finish()
        check(fixed() == ["Paths — 1 manual follow-up"], "a fix that took longer shows at the next return")
        model.becameActive()
        check(!model.running, "nothing left to fix, nothing to check again")

        model.previewRepair()
        try await finish()
        model.check()
        try await finish()
        check(model.previewError != nil && model.errorMessage == nil, "a failed preview keeps its own error")
        print("PASS: Setup Doctor counts, details, drift, fixes, and shared Ghostty command execution")
    }
}
