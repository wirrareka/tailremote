import Foundation

/// macOS virtual key codes to the DOM `KeyboardEvent.code` names used on the wire.
public enum KeyCodes {
    // Indexed by virtual key code; mirrors PlatformInput.keyCodes in the macOS host.
    private static let table: [String] = """
    KeyA,KeyS,KeyD,KeyF,KeyH,KeyG,KeyZ,KeyX,KeyC,KeyV,IntlBackslash,KeyB,KeyQ,KeyW,KeyE,KeyR,KeyY,KeyT,\
    Digit1,Digit2,Digit3,Digit4,Digit6,Digit5,Equal,Digit9,Digit7,Minus,Digit8,Digit0,BracketRight,KeyO,\
    KeyU,BracketLeft,KeyI,KeyP,Enter,KeyL,KeyJ,Quote,KeyK,Semicolon,Backslash,Comma,Slash,KeyN,KeyM,Period,\
    Tab,Space,Backquote,Backspace,,Escape,MetaRight,MetaLeft,ShiftLeft,CapsLock,AltLeft,ControlLeft,\
    ShiftRight,AltRight,ControlRight,Fn,F17,NumpadDecimal,,NumpadMultiply,,NumpadAdd,,NumLock,\
    AudioVolumeUp,AudioVolumeDown,AudioVolumeMute,NumpadDivide,NumpadEnter,,NumpadSubtract,F18,F19,\
    NumpadEqual,Numpad0,Numpad1,Numpad2,Numpad3,Numpad4,Numpad5,Numpad6,Numpad7,F20,Numpad8,Numpad9,\
    IntlYen,IntlRo,NumpadComma,F5,F6,F7,F3,F8,F9,Lang2,F11,Lang1,F13,F16,F14,,F10,ContextMenu,F12,,F15,\
    Insert,Home,PageUp,Delete,F4,End,F2,PageDown,F1,ArrowLeft,ArrowRight,ArrowDown,ArrowUp
    """.split(separator: ",", omittingEmptySubsequences: false).map(String.init)

    public static func code(for keyCode: UInt16) -> String? {
        guard Int(keyCode) < table.count, !table[Int(keyCode)].isEmpty else { return nil }
        return table[Int(keyCode)]
    }

    public static func modifier(for code: String) -> Modifiers? {
        switch code {
        case "ShiftLeft", "ShiftRight": return .shift
        case "ControlLeft", "ControlRight": return .control
        case "AltLeft", "AltRight": return .option
        case "MetaLeft", "MetaRight": return .command
        default: return nil
        }
    }

    public static func swappingControlAndCommand(_ code: String) -> String {
        switch code {
        case "ControlLeft": return "MetaLeft"
        case "ControlRight": return "MetaRight"
        case "MetaLeft": return "ControlLeft"
        case "MetaRight": return "ControlRight"
        default: return code
        }
    }
}
