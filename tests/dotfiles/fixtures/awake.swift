import AppKit

@main struct AwakeChecks {
    @MainActor static func main() {
        func check(_ value: Bool, _ message: String) {
            if !value { print("FAIL: " + message); exit(1) }
        }
        let sun = "sun.max.fill", pointer = "cursorarrow.motionlines", moon = "moon"
        let expected: [(keepAwake: Bool, jiggle: Bool, allowed: Bool, symbol: String, text: String)] = [
            (true, false, false, sun, "Awake — Keep Awake is on"),
            (true, true, true, sun, "Awake — Keep Awake and Mouse Jiggle are on"),
            (true, true, false, sun, "Awake — Keep Awake is on, but Mouse Jiggle needs Accessibility permission"),
            (false, true, true, pointer, "Awake — Mouse Jiggle is on"),
            (false, true, false, moon, "Awake — Mouse Jiggle needs Accessibility permission"),
            (false, false, true, moon, "Awake is off")
        ]
        for state in expected {
            let icon = AwakeDelegate.icon(keepAwake: state.keepAwake, jiggle: state.jiggle, canPostEvents: state.allowed)
            check(icon == (state.symbol, state.text), "\(icon) should be: \(state.text)")
            check(NSImage(systemSymbolName: icon.symbol, accessibilityDescription: nil) != nil, "no symbol \(icon.symbol)")
        }
        func click(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
        }
        check(AwakeDelegate.opensMenu(click(.rightMouseUp)), "a right click opens the menu")
        check(AwakeDelegate.opensMenu(click(.leftMouseUp, .control)), "a Control-click opens the menu")
        check(!AwakeDelegate.opensMenu(click(.leftMouseUp)) && !AwakeDelegate.opensMenu(nil), "a click toggles Keep Awake")
        print("PASS: Awake icon, tooltip, and clicks")
    }
}
