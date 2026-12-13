import Carbon

/// A global shortcut through Carbon `RegisterEventHotKey`: no Accessibility permission needed.
@MainActor
final class GlobalHotKey {
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private let action: () -> Void
    private let identifier: EventHotKeyID

    init(id: UInt32, action: @escaping () -> Void) {
        self.action = action
        self.identifier = EventHotKeyID(signature: 0x52584650, id: id) // RXFP
    }

    /// Returns `noErr` on success (a conflicting shortcut yields `eventHotKeyExistsErr`).
    func register(keyCode: UInt32, modifiers: UInt32) -> OSStatus {
        unregister()
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let handlerStatus = InstallEventHandler(target, Self.handleEvent, 1, &type,
                                                Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard handlerStatus == noErr else { return handlerStatus }
        let status = RegisterEventHotKey(keyCode, modifiers, identifier, target, 0, &registration)
        if status != noErr { unregister() }
        return status
    }

    func unregister() {
        if let registration { UnregisterEventHotKey(registration); self.registration = nil }
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }

    private static let handleEvent: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return OSStatus(eventNotHandledErr) }
        var pressed = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
        guard status == noErr else { return OSStatus(eventNotHandledErr) }
        let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
        return MainActor.assumeIsolated {
            guard pressed.signature == hotKey.identifier.signature, pressed.id == hotKey.identifier.id else {
                return OSStatus(eventNotHandledErr)
            }
            hotKey.action()
            return noErr
        }
    }
}

/// "cmd+shift+e" -> Carbon key code and modifier mask (ANSI positions).
enum ShortcutParser {
    static let keyCodes: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab, "escape": kVK_Escape,
        "`": kVK_ANSI_Grave, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
    ]

    static func parse(_ text: String) -> (keyCode: UInt32, modifiers: UInt32)? {
        var modifiers = 0
        var key: Int?
        for part in text.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "cmd", "command", "super": modifiers |= cmdKey
            case "shift": modifiers |= shiftKey
            case "alt", "opt", "option": modifiers |= optionKey
            case "ctrl", "control": modifiers |= controlKey
            default:
                guard key == nil, let code = keyCodes[part] else { return nil }
                key = code
            }
        }
        guard let key, modifiers != 0 else { return nil }  // a bare key would steal normal typing
        return (UInt32(key), UInt32(modifiers))
    }
}
