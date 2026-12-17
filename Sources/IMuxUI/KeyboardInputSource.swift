import Carbon

/// Keyboard input source (input method). Does one thing: when keyboard focus enters the terminal and the current source is an input method (Chinese Pinyin, WeChat IME, etc.),
/// switch to the user's English keyboard layout (ABC / US): the terminal is mostly for typing commands, and having to switch manually after arriving in Chinese is annoying (owner decision, 2026-10-28).
///
/// **Switch once, do not lock.** Do not use `NSTextInputContext.allowedInputSourceLocales` (the Roman-only kind for password fields):
/// that would make Chinese untypable in the terminal, blocking Chinese prompts for Claude Code and Chinese commit messages. After the switch the user can go back to Chinese manually at any time.
///
/// It can only change the input source, not the IME's own Chinese / English mode (the Shift toggle in WeChat IME): so the target is a layout
/// such as ABC, not switching the IME to English mode.
enum KeyboardInputSource {
    /// Whether to switch from the current source: only when it is not a keyboard layout (= some IME or one of its input modes). If it is already ABC / US or similar, leave it,
    /// so a user-chosen German or French layout is not replaced.
    static func needsSwitch(currentType: String?) -> Bool {
        currentType != (kTISTypeKeyboardLayout as String)
    }

    /// Switch to "the current ASCII-capable keyboard layout" (`TISCopyCurrentASCIICapableKeyboardLayoutInputSource`: the English layout
    /// the user enabled in the system, ABC or US) rather than looking for ABC by name: some people enable only US.
    @MainActor
    static func selectASCIILayout() {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              needsSwitch(currentType: stringProperty(current, kTISPropertyInputSourceType)),
              let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else { return }
        TISSelectInputSource(ascii)
    }

    private static func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }
}
