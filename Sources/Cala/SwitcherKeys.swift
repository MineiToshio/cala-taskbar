import AppKit

/// Keyboard decisions are made on the tap thread. UI and window work consume the resulting commands on main.
struct SwitcherKeys {
    enum Command {
        case open(UUID, backwards: Bool)
        case navigate(UUID, key: Int64, backwards: Bool, typed: String?)
        case commit(UUID)
        case minimize(pid_t)
    }

    var replaceCmdTab = false
    var frontPID: pid_t?
    var selection: UUID?
    private var trigger: CGEventFlags = .maskAlternate
    private var released = false
    private var swallowed = Set<Int64>()

    mutating func reset() {
        selection = nil
        swallowed.removeAll()
    }

    mutating func handle(_ type: CGEventType, _ event: CGEvent) -> (Bool, Command?) {
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp { return (swallowed.remove(key) != nil, nil) }

        let flags = event.flags
        if type == .flagsChanged {
            if let selection, !released, !flags.contains(trigger) {
                released = true
                return (false, .commit(selection))
            }
            return (false, nil)
        }
        guard type == .keyDown else { return (false, nil) }
        let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        // Repeats and key-up continue to belong to the owner of the original press.
        if repeating { return (swallowed.contains(key), nil) }
        swallowed.remove(key)
        let modifiers = flags.intersection([.maskCommand, .maskAlternate, .maskControl])
        let backwards = flags.contains(.maskShift)
        if let selection, !released {
            guard flags.contains(trigger) else { return (false, nil) }
            let navigation = [48, 53, 36, 123, 124, 125, 126].contains(key)
            let typed: String? = navigation || key == 51 ? nil : Self.typedCharacter(from: event)
            guard navigation || key == 51 || typed != nil else { return (false, nil) }
            if key == 36 { released = true }
            swallowed.insert(key)
            return (true, .navigate(selection, key: key, backwards: backwards, typed: typed))
        }

        if selection == nil, key == 46, modifiers == .maskCommand, !backwards {
            let target = pid_t(exactly: event.getIntegerValueField(.eventTargetUnixProcessID))
            guard let pid = target.flatMap({ $0 > 0 ? $0 : nil }) ?? frontPID, pid != getpid() else { return (false, nil) }
            swallowed.insert(key)
            return (true, .minimize(pid))
        }
        if key == 48, modifiers == .maskAlternate || (replaceCmdTab && modifiers == .maskCommand) {
            trigger = modifiers
            released = false
            let token = UUID()
            selection = token
            swallowed.insert(key)
            return (true, .open(token, backwards: backwards))
        }
        return (false, nil)
    }

    private static func typedCharacter(from event: CGEvent) -> String? {
        guard let text = NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.lowercased(),
              text.count == 1, let character = text.first,
              character.isLetter || character.isNumber || character == " " || character == "/" else { return nil }
        return text
    }
}
