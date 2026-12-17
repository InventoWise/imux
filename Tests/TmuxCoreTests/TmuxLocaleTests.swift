import Testing
@testable import TmuxCore

/// The rules of `TmuxLocale.utf8Hardened`.
///
/// The contract in one sentence: **return an environment that "tmux's own LC_ALL → LC_CTYPE → LANG resolution gives
/// UTF-8", with as few changes as possible**. If the user already has UTF-8, do not change a single byte —
/// overriding it with English would also change the language of programs in the pane, which is not what we want.
@Suite("Locale hardening of spawned tmux child processes")
struct TmuxLocaleTests {
    // MARK: - Cases that need patching

    @Test("An empty environment (a GUI app launched from Finder) gets LC_CTYPE added")
    func emptyEnvironmentGetsCType() {
        let hardened = TmuxLocale.utf8Hardened([:])
        #expect(hardened["LC_CTYPE"] == "en_US.UTF-8")
        // Patch only the character encoding, not the language: LANG decides which language programs in the pane speak, and we must not touch it.
        #expect(hardened["LANG"] == nil)
        #expect(hardened["LC_ALL"] == nil)
    }

    @Test("A non-UTF-8 LANG is overridden by LC_CTYPE, and LANG itself is kept")
    func nonUTF8LangIsOverriddenByCType() {
        let hardened = TmuxLocale.utf8Hardened(["LANG": "zh_CN.GB18030"])
        #expect(hardened["LC_CTYPE"] == "en_US.UTF-8", "LC_CTYPE takes priority over LANG, so patching it is enough")
        #expect(hardened["LANG"] == "zh_CN.GB18030", "the language is the user's choice and must not be changed")
    }

    @Test("A non-UTF-8 LC_CTYPE is replaced in place")
    func nonUTF8CTypeIsReplaced() {
        let hardened = TmuxLocale.utf8Hardened(["LC_CTYPE": "C", "LANG": "en_US.UTF-8"])
        #expect(hardened["LC_CTYPE"] == "en_US.UTF-8")
    }

    /// `LC_ALL` overrides `LC_CTYPE`, so when it is non-UTF-8 patching `LC_CTYPE` is **ineffective**
    /// (measured: `LC_ALL=C LC_CTYPE=en_US.UTF-8` still reads back underscores).
    /// The way to make it step aside is to **delete** it rather than rewrite it to UTF-8: after deleting, the language is still determined by the user's
    /// `LANG`; rewriting would change the language to English too, with a much larger blast radius than the encoding.
    @Test("A non-UTF-8 LC_ALL is removed so that LC_CTYPE takes effect")
    func nonUTF8LCAllIsRemoved() {
        let hardened = TmuxLocale.utf8Hardened(["LC_ALL": "C"])
        #expect(hardened["LC_ALL"] == nil)
        #expect(hardened["LC_CTYPE"] == "en_US.UTF-8")
    }

    /// After deleting `LC_ALL`, if the user's `LANG` is itself UTF-8, stop there —
    /// there is no need to patch an `en_US` ctype over their `ja_JP`.
    @Test("After LC_ALL is removed, if LANG is already UTF-8, LC_CTYPE is not patched")
    func removingLCAllCanBeEnough() {
        let hardened = TmuxLocale.utf8Hardened(["LC_ALL": "C", "LANG": "ja_JP.UTF-8"])
        #expect(hardened["LC_ALL"] == nil)
        #expect(hardened["LC_CTYPE"] == nil, "LANG is already UTF-8, so their ctype must not be overridden")
        #expect(hardened["LANG"] == "ja_JP.UTF-8")
    }

    // MARK: - Cases that must not be touched

    @Test("An environment that is already UTF-8 is returned as is", arguments: [
        ["LANG": "zh_CN.UTF-8"],
        ["LC_CTYPE": "ja_JP.UTF-8"],
        ["LC_ALL": "de_DE.UTF-8", "LANG": "de_DE.UTF-8"],
        // tmux accepts both "UTF8" and "UTF-8" (strcasestr); we stay consistent with it.
        ["LANG": "en_US.utf8"],
    ])
    func alreadyUTF8IsLeftAlone(environment: [String: String]) {
        #expect(TmuxLocale.utf8Hardened(environment) == environment)
    }

    /// An empty string equals unset — tmux itself judges it this way (`== NULL || *ss == '\0'`).
    @Test("An empty string is treated as unset; keep looking at the next variable")
    func emptyValuesAreTreatedAsUnset() {
        let hardened = TmuxLocale.utf8Hardened(["LC_ALL": "", "LC_CTYPE": "", "LANG": "ko_KR.UTF-8"])
        #expect(hardened["LC_CTYPE"] == "", "LANG is already UTF-8, so an empty LC_CTYPE need not be touched")
        #expect(hardened["LANG"] == "ko_KR.UTF-8")
    }

    /// Not a single unrelated variable may be lost — this environment is handed to the tmux child process as is,
    /// and missing even one `PATH` or `SSH_AUTH_SOCK` is a real problem.
    @Test("Variables unrelated to locale are left untouched")
    func unrelatedVariablesSurvive() {
        let hardened = TmuxLocale.utf8Hardened(["PATH": "/usr/bin", "SSH_AUTH_SOCK": "/tmp/s"])
        #expect(hardened["PATH"] == "/usr/bin")
        #expect(hardened["SSH_AUTH_SOCK"] == "/tmp/s")
    }
}
