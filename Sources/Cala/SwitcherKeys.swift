import CoreGraphics
import CoreServices
import Foundation

/// The key map of a keyboard layout, copied on the main thread. AppKit and Text Input Sources trap when they translate a
/// key on any other thread, so the tap thread only reads this copy.
struct SwitcherKeyMap {
    private let data: Data

    init(_ data: Data) { self.data = data }

    /// What the key types with Shift as the only modifier. Dead keys type nothing.
    func characters(for event: CGEvent) -> String? {
        let key = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let keyboard = UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeyboardType))
        let modifiers: UInt32 = event.flags.contains(.maskShift) ? 2 : 0 // Carbon's shiftKey >> 8
        var dead: UInt32 = 0, length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        let status = data.withUnsafeBytes { bytes in
            UCKeyTranslate(bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress, key, UInt16(kUCKeyActionDown), modifiers,
                           keyboard, 0, &dead, characters.count, &length, &characters)
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: length)
    }
}

/// Keyboard decisions are made on the tap thread. UI and window work consume the resulting commands on main.
/// Nothing here may call AppKit or Text Input Sources.
struct SwitcherKeys {
    enum Command {
        case open(UUID, backwards: Bool)
        case navigate(UUID, key: Int64, backwards: Bool, typed: String?)
        case commit(UUID)
        case minimize(pid_t)
    }

    var replaceCmdTab = false
    var frontPID: pid_t?
    var keyMap: SwitcherKeyMap?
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
            let typed: String? = navigation || key == 51 ? nil : typedCharacter(from: event)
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

    private func typedCharacter(from event: CGEvent) -> String? {
        guard let text = keyMap?.characters(for: event)?.lowercased(),
              text.count == 1, let character = text.first,
              character.isLetter || character.isNumber || character == " " || character == "/" else { return nil }
        return text
    }
}
