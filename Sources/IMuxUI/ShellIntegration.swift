import Darwin
import Foundation
import TmuxCore

/// Shell integration (`docs/shell-integration.md`): emits OSC 133 before the prompt and runs `tmux set -p @imux_exit code:time`.
///
/// This file holds the hook bodies, the pure functions that recognize / append / remove "our two lines" in an rc file,
/// and `ShellIntegrationInstaller`, which decides which files to write and does the actual reading and writing.
/// The UI is in `ShellIntegrationSheet`.
///
/// **iMux only edits an rc file after the user clicks install / uninstall, and only appends / removes the fixed two lines**
/// (spec 2026-10-16-imux-session-status-design.md §3.1, as revised). Every other byte of the rc file is left alone.
public enum ShellIntegrationShell: String, CaseIterable, Sendable, Identifiable {
    case zsh, bash

    public var id: String { rawValue }

    /// Inferred from the login shell path (`/bin/zsh`, `/opt/homebrew/bin/bash`). Other shells return nil.
    public init?(loginShellPath: String) {
        self.init(rawValue: (loginShellPath as NSString).lastPathComponent)
    }

    /// The hook file, relative to HOME.
    public var hookRelativePath: String { ".config/imux/shell-integration.\(rawValue)" }

    /// The comment line appended to the rc file; uninstalling uses it to recognize "our two lines".
    public static let marker = "# iMux shell integration (command status bar, sidebar failure mark)"

    /// Comment lines written by earlier (Chinese-language) releases; uninstalling still recognizes them so that
    /// rc files edited by those versions are cleaned up too. Data, not documentation: keep byte-exact.
    static let legacyMarkers = ["# iMux shell 集成（命令状态条、侧栏失败标记）"]

    /// The source line appended to the rc file. It loads only in interactive shells: scripts and `zsh -c` need not pay
    /// for a tmux process at every prompt; `-r` keeps the rc file from erroring if the hook file was deleted.
    ///
    /// The bash line is written so POSIX sh can parse it too, because it may land in `~/.profile` (see
    /// `ShellRCEdit.bashLoginTarget`), which `/bin/sh -l` also reads. Measured (macOS 26's bash 3.2, zsh with
    /// `emulate sh`): a login interactive bash loads the hook; `sh -l -c` and non-interactive bash skip it without errors.
    public var sourceLine: String {
        let path = "~/" + hookRelativePath
        switch self {
        case .zsh: return "[[ -o interactive && -r \(path) ]] && source \(path)"
        case .bash: return "[ -n \"$BASH_VERSION\" ] && [ -r \(path) ] && case $- in *i*) . \(path) ;; esac"
        }
    }

    /// Hook revision: written to the pane option `@imux_hook` (`revision:pid`) when the hook loads, so iMux can tell
    /// whether an already-open shell still runs an old hook. **Bump it whenever the hook body changes** (the number in
    /// the doc's code blocks changes with it; `ShellIntegrationTests` checks that both sides match).
    /// 2 = the first hook with a revision tag and USR1 reload; earlier hooks do not write `@imux_hook`.
    /// 3 = zsh's USR1 handler also redraws the prompt and restores A / B (a screen restored after a window switch has no such marks).
    /// 4 = per-session command history (spec 2026-10-24-imux-per-session-history-design): commands are recorded in
    ///     `History/<socket>/<session name>.{zsh,bash}_history`, loaded before the first prompt and placed above the global history.
    /// 5 = when zsh swaps the hook in inside an already-open shell, back-fill the commands typed before the swap into
    ///     the session history (owner report, 2026-10-24: `pnpm dev` was running during the hook update and the
    ///     history panel was empty afterwards).
    /// 6 = only the comments inside the hook body were translated to English; behavior is unchanged.
    public static let hookRevision = 6

    /// The hook body, character for character identical to the matching code block in `docs/shell-integration.md`
    /// (checked by `ShellIntegrationTests`). Both can be loaded several times without hooking twice: an rc file being
    /// sourced twice in one shell is common.
    public var hookBody: String {
        switch self {
        case .zsh: return """
            # iMux: command status bar, click-to-position cursor (OSC 133), sidebar "failed" mark (@imux_exit) and per-session command history
            zmodload zsh/datetime
            autoload -Uz add-zle-hook-widget
            # Put this session's history file path in REPLY; return 1 when not in tmux or the session name is not known yet.
            _imux_hist_file() {
              [[ -n $TMUX && -n $_imux_session ]] || return 1
              REPLY="${IMUX_HISTORY_DIR:-$HOME/Library/Application Support/iMux/History}/${${TMUX%%,*}:t}/${${_imux_session//\\%/%25}//\\//%2F}.zsh_history"
            }
            # Read once before the first prompt: zsh reads HISTFILE only after the startup files, so loading now puts this session's commands above the global history.
            _imux_hist_load() {
              _imux_hist_file && [[ -r $REPLY ]] || return 0
              # Over 256 KB: keep only the last 2000 lines.
              (( $(command wc -c < "$REPLY") > 262144 )) && command tail -n 2000 "$REPLY" >| "$REPLY.$$" && command mv -f "$REPLY.$$" "$REPLY"
              fc -R "$REPLY"
            }
            # The hook was swapped in inside an already-open shell (reloaded after iMux updated it): back-fill the commands typed in this shell before the swap.
            # fc -I lists only what this shell typed itself, not what was read from the global file; entries already in the file are not repeated. A freshly started shell has nothing here.
            _imux_hist_seed() {
              _imux_hist_file || return 0
              local -A seen
              local num ts line nl=$'\\n'
              [[ -r $REPLY ]] && for line in "${(@f)$(<$REPLY)}"; do seen[${line#*;}]=1; done
              fc -lI -t '%s' 1 2>/dev/null | while read -r num ts line; do
                line=${history[$num]}
                [[ -z $line || $line == ' '* || -n ${seen[$line]} ]] && continue
                seen[$line]=1
                [[ -d ${REPLY:h} ]] || command mkdir -p -m 700 "${REPLY:h:h}" "${REPLY:h}"
                print -r -- ": $ts:0;${line//$nl/\\\\$nl}" >> "$REPLY"
              done
            }
            _imux_precmd() {
              local code=$?
              printf '\\e]133;D;%s\\a\\e]133;A;cl=m\\a' "$code"
              # The same tmux client also asks for the session name: after a rename, the next prompt writes to the history file under the new name.
              [[ -n $TMUX ]] && _imux_session=$(command tmux set -p @imux_exit "$code:$EPOCHSECONDS" \\; display -p -t "$TMUX_PANE" '#{session_name}' 2>/dev/null)
              [[ -n $_imux_hist_loaded ]] || { _imux_hist_loaded=1; _imux_hist_load; }
              [[ -n $_imux_hist_seeded ]] || { _imux_hist_seeded=1; _imux_hist_seed; }
            }
            _imux_preexec() {
              printf '\\e]133;C\\a'
              # Record the command in this session's history as soon as it runs (survives a killed server); commands starting with a space are skipped, like HIST_IGNORE_SPACE.
              [[ -n $1 && $1 != ' '* ]] && _imux_hist_file || return 0
              [[ -d ${REPLY:h} ]] || command mkdir -p -m 700 "${REPLY:h:h}" "${REPLY:h}"
              # Multi-line commands follow zsh's own format: a backslash at the end of each line.
              local nl=$'\\n'
              print -r -- ": $EPOCHSECONDS:0;${1//$nl/\\\\$nl}" >> "$REPLY"
            }
            # Emit B when the prompt is drawn and editing starts: cells after B count as input, so a click can move the cursor there.
            _imux_line_init() { printf '\\e]133;B\\a'; }
            # Bold the typed command (it stays on screen after Return); an existing default: setting is left alone.
            (( ${zle_highlight[(I)default:*]} )) || zle_highlight+=(default:bold)
            (( ${precmd_functions[(I)_imux_precmd]} )) || precmd_functions+=(_imux_precmd)
            (( ${preexec_functions[(I)_imux_preexec]} )) || preexec_functions+=(_imux_preexec)
            add-zle-hook-widget line-init _imux_line_init
            # A continuation line (PS2) is a fresh round of line editing: the previous line is already submitted and the cursor cannot go back, so start a new group; B is still emitted by line-init.
            [[ $PS2 == *'133;A'* ]] || PS2=$'%{\\e]133;A;cl=m\\a%}'"$PS2"
            # Already-open shells pick up the new hook: after iMux replaces the hook file it sends this shell USR1 and the hook reloads itself (waiting for a running command to finish).
            # If you handle USR1 yourself the hook does not take it over, and iMux instead types source for you while the shell is idle.
            _imux_hook_file=${${(%):-%x}:A}
            _imux_reload_pid=0
            if [[ $functions[TRAPUSR1] == *_imux_hook_file* ]] || { (( ! ${+functions[TRAPUSR1]} )) && [[ $(trap) != *USR1* ]]; }; then
              TRAPUSR1() {
                [[ -r $_imux_hook_file ]] && source $_imux_hook_file
                # Redraw the prompt while editing a command line, wrapped in A / B: after a window switch the screen iMux restores with capture-pane has no such marks.
                zle && { local PS1=$'%{\\e]133;A;cl=m\\a%}'"$PS1"$'%{\\e]133;B\\a%}'; zle reset-prompt; }
              }
              _imux_reload_pid=$$
            fi
            # Tell iMux which hook revision this shell loaded and the pid that accepts the reload signal (0 = none).
            [[ -n $TMUX ]] && command tmux set -p @imux_hook "\(Self.hookRevision):$_imux_reload_pid" 2>/dev/null

            """
        case .bash: return """
            # iMux: command status bar, click-to-position cursor (OSC 133), sidebar "failed" mark (@imux_exit) and per-session command history
            _imux_prompt() {
              local code=$? ts=${EPOCHSECONDS:-$(date +%s)}
              printf '\\e]133;D;%s\\a\\e]133;A;cl=m\\a' "$code"
              if [[ -n $TMUX ]]; then
                # The same tmux client also asks for the session name: after a rename, the next prompt writes to the history file under the new name.
                _imux_session=$(command tmux set -p @imux_exit "$code:$ts" \\; display -p -t "$TMUX_PANE" '#{session_name}' 2>/dev/null)
                _imux_hist_sync "$ts"
              fi
              return "$code"   # keep $? unchanged for the rest of the prompt logic
            }
            # Put this session's history file path in _imux_hist; return 1 while the session name is not known yet.
            _imux_hist_file() {
              [[ -n $_imux_session ]] || return 1
              local socket=${TMUX%%,*} name=${_imux_session//\\%/%25}
              _imux_hist="${IMUX_HISTORY_DIR:-$HOME/Library/Application Support/iMux/History}/${socket##*/}/${name//\\//%2F}.bash_history"
            }
            # bash has no preexec: record the previous command when the prompt returns (if the server is killed while it runs, that one is not recorded).
            # Whether a command is new is decided by the last entry's number: HISTCMD inside PROMPT_COMMAND is always 1 on bash 3.2 (measured).
            # Read once before the first prompt: bash reads HISTFILE only after the startup files, so loading now puts this session's commands above the global history.
            _imux_hist_sync() {
              local entry num
              entry=$(HISTTIMEFORMAT= builtin history 1)
              entry=${entry#"${entry%%[! ]*}"}
              num=${entry%% *}
              if [[ -n $_imux_hist_n && $num != "$_imux_hist_n" ]] && _imux_hist_file; then
                entry=${entry#"$num"  }
                # Entries starting with a space are skipped, like HISTCONTROL=ignorespace.
                if [[ -n $entry && $entry != ' '* ]]; then
                  [[ -d ${_imux_hist%/*} ]] || command mkdir -p -m 700 "${_imux_hist%/*/*}" "${_imux_hist%/*}"
                  printf '#%s\\n%s\\n' "$1" "$entry" >> "$_imux_hist"
                fi
              fi
              _imux_hist_n=$num
              if [[ -z $_imux_hist_loaded ]]; then
                _imux_hist_loaded=1
                if _imux_hist_file && [[ -r $_imux_hist ]]; then
                  # Over 256 KB: keep only the last 2000 lines.
                  (( $(command wc -c < "$_imux_hist") > 262144 )) && command tail -n 2000 "$_imux_hist" > "$_imux_hist.$$" && command mv -f "$_imux_hist.$$" "$_imux_hist"
                  builtin history -r "$_imux_hist"
                  entry=$(HISTTIMEFORMAT= builtin history 1)
                  entry=${entry#"${entry%%[! ]*}"}
                  _imux_hist_n=${entry%% *}
                fi
              fi
            }
            # Append B to the end of the prompt: cells after B count as input, so a click can move the cursor there.
            # Runs last in PROMPT_COMMAND so themes (starship etc.) finish rewriting PS1 first.
            _imux_mark_input() {
              local code=$?
              [[ $PS1 == *'133;B'* ]] || PS1+='\\[\\e]133;B\\a\\]'
              return "$code"
            }
            case ";${PROMPT_COMMAND};" in
              *";_imux_prompt;"*) ;;
              *) PROMPT_COMMAND="_imux_prompt${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
            esac
            case ";${PROMPT_COMMAND};" in
              *";_imux_mark_input;"*) ;;
              *) PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND;}_imux_mark_input" ;;
            esac
            # A continuation line (PS2) is a fresh round of line editing: the previous line is already submitted and the cursor cannot go back, so start a new group.
            [[ $PS2 == *'133;A'* ]] || PS2='\\[\\e]133;A;cl=m\\a\\]'"$PS2"'\\[\\e]133;B\\a\\]'
            # Already-open shells pick up the new hook: after iMux replaces the hook file it sends this shell USR1 and the hook reloads itself (waiting for a running command to finish).
            # If you handle USR1 yourself the hook does not take it over, and iMux instead types source for you while the shell is idle.
            _imux_hook_file=${BASH_SOURCE[0]}
            _imux_reload_pid=0
            case $(trap -p USR1) in
              ''|*_imux_hook_file*) trap '[ -r "$_imux_hook_file" ] && . "$_imux_hook_file"' USR1; _imux_reload_pid=$$ ;;
            esac
            # Tell iMux which hook revision this shell loaded and the pid that accepts the reload signal (0 = none).
            [[ -n $TMUX ]] && command tmux set -p @imux_hook "\(Self.hookRevision):$_imux_reload_pid" 2>/dev/null

            """
        }
    }

    /// The full text written to the hook file: a note that iMux owns the file, followed by the body.
    public var hookFileContents: String {
        "# Generated by iMux. \"Update Hook\" in iMux Settings → Shell Integration overwrites it; \"Remove Hook\" deletes it.\n" + hookBody
    }
}

/// Pure functions over rc file contents. They work line by line and keep line endings as they are.
public enum ShellRCEdit {
    /// The lines in an rc file that relate to the hook file.
    public struct Scan: Equatable, Sendable {
        /// Has the source line we appended (leading / trailing whitespace ignored).
        public var hasOurLine: Bool
        /// Has some other, uncommented line that mentions the hook file (e.g. a hand-written `source ~/.config/imux/…`
        /// from older docs). Such a line counts as "installed" so we do not append another; uninstalling does not remove it, since we did not write it.
        public var hasForeignReference: Bool

        public var references: Bool { hasOurLine || hasForeignReference }
    }

    public static func scan(_ rc: String, shell: ShellIntegrationShell) -> Scan {
        var result = Scan(hasOurLine: false, hasForeignReference: false)
        let fileName = (shell.hookRelativePath as NSString).lastPathComponent
        for line in lines(rc) {
            let trimmed = trim(line.content)
            if trimmed == shell.sourceLine {
                result.hasOurLine = true
            } else if !trimmed.hasPrefix("#"), trimmed.contains("imux/\(fileName)") {
                result.hasForeignReference = true
            }
        }
        return result
    }

    /// The rc file after installing. Returned unchanged if it already references the hook file (idempotent).
    /// When the original content does not end in a newline, one is added first; otherwise our comment would be glued to the user's last line.
    public static func installing(_ rc: String, shell: ShellIntegrationShell) -> String {
        guard !scan(rc, shell: shell).references else { return rc }
        var result = rc
        if !result.isEmpty, !result.hasSuffix("\n") { result += "\n" }
        return result + ShellIntegrationShell.marker + "\n" + shell.sourceLine + "\n"
    }

    /// The rc file after uninstalling: removes our source line and the comment line right above it. Other lines (including
    /// hand-written source lines and identical comments elsewhere) are untouched. Returned unchanged if our line is absent.
    public static func uninstalling(_ rc: String, shell: ShellIntegrationShell) -> String {
        let all = lines(rc)
        var drop = Set<Int>()
        for (index, line) in all.enumerated() where trim(line.content) == shell.sourceLine {
            drop.insert(index)
            if index > 0, ([ShellIntegrationShell.marker] + ShellIntegrationShell.legacyMarkers).contains(trim(all[index - 1].content)) {
                drop.insert(index - 1)
            }
        }
        guard !drop.isEmpty else { return rc }
        return all.enumerated().filter { !drop.contains($0.offset) }
            .map { $0.element.content + $0.element.ending }.joined()
    }

    /// Which file a login bash needs written besides `.bashrc`.
    public enum BashLoginTarget: Equatable, Sendable {
        /// The login file already sources `.bashrc`: writing `.bashrc` alone is enough.
        case viaBashrc
        /// Also append to this file (relative to HOME).
        case file(String)
    }

    /// Why this check exists: on macOS tmux starts **login** shells by default, and a login bash reads only the **first
    /// existing** of `~/.bash_profile`, `~/.bash_login` and `~/.profile`, never `~/.bashrc`. So:
    /// - that file sources `.bashrc` → write `.bashrc` only;
    /// - it does not → write into that file too (not into a file later in the order: bash would never read it);
    /// - none of the three exists → create `~/.bash_profile`. Nothing is shadowed by it, so this is safe.
    /// Never create a file that sorts before an existing one: bash would stop reading the user's original `.profile`.
    /// The arguments give the contents in the order above; nil = does not exist.
    public static func bashLoginTarget(bashProfile: String?, bashLogin: String?, profile: String?) -> BashLoginTarget {
        let candidates = [(".bash_profile", bashProfile), (".bash_login", bashLogin), (".profile", profile)]
        guard let (name, content) = candidates.first(where: { $0.1 != nil }), let content else {
            return .file(".bash_profile")
        }
        let sourcesBashrc = lines(content).contains { line in
            let trimmed = trim(line.content)
            return !trimmed.hasPrefix("#") && trimmed.contains(".bashrc")
        }
        return sourcesBashrc ? .viaBashrc : .file(name)
    }

    private struct Line { var content: Substring; var ending: String }

    private static func trim(_ text: Substring) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Splits into lines, keeping each line's ending (the last line may have none); deleting a line removes its ending
    /// too and the remaining lines are joined back unchanged.
    /// Note that Swift treats `\r\n` as **one** Character and `firstIndex(of: "\n")` does not find it (measured in a
    /// unit test), so both must be recognized, or a CRLF rc file would be treated as a single line.
    private static func lines(_ text: String) -> [Line] {
        var result: [Line] = []
        var rest = text[...]
        while let newline = rest.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }) {
            result.append(Line(content: rest[..<newline], ending: String(rest[newline])))
            rest = rest[rest.index(after: newline)...]
        }
        if !rest.isEmpty { result.append(Line(content: rest, ending: "")) }
        return result
    }
}

/// Decides which files to write and reads / writes them. HOME and the zsh config directory are injected; tests use a
/// temporary directory and never touch the developer's dotfiles.
public struct ShellIntegrationInstaller: Sendable {
    public enum Status: Equatable, Sendable {
        case notInstalled
        /// The hook file exists and every rc file that should reference it does. `outdated` = the hook file is not this
        /// revision (installing again updates it).
        case installed(outdated: Bool)
        /// Only partly installed (e.g. only in `.bashrc` and not in the login file, or the hook file was deleted). Installing again completes it.
        case partial
    }

    public let home: URL
    /// The directory zsh reads its rc files from: `$ZDOTDIR`, or HOME when it is unset.
    public let zshConfigDir: URL

    public init(home: URL, zshConfigDir: URL? = nil) {
        self.home = home
        self.zshConfigDir = zshConfigDir ?? home
    }

    /// The real HOME; the zsh config directory is asked from zsh on the spot. It spawns a subprocess (time-limited) and is
    /// only called when the settings page opens.
    public static func live() -> ShellIntegrationInstaller {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ShellIntegrationInstaller(home: home, zshConfigDir: probeZshConfigDir(home: home))
    }

    /// Asks zsh itself what `$ZDOTDIR` is. `ZDOTDIR` is usually set in `~/.zshenv` and is absent from a GUI process's
    /// environment, so looking only at our own environment would write the wrong file; `zsh -c` always reads `.zshenv`
    /// (and `/etc/zshenv`), so what it prints is the directory an interactive zsh actually uses (measured:
    /// `export ZDOTDIR=$HOME/.config/zsh` in `.zshenv` → prints that path).
    /// ZDOTDIR is first removed from our own environment (the test process points it at a temporary directory, see
    /// `TestShellIsolation`). Falls back to HOME when it cannot be determined (timeout, no zsh).
    /// Uses `BoundedSubprocess`: `.zshenv` may contain slow commands.
    public static func probeZshConfigDir(home: URL, zsh: String = "/bin/zsh",
                                         environment: [String: String] = ProcessInfo.processInfo.environment)
        -> URL {
        var env = environment
        env["ZDOTDIR"] = nil
        env["HOME"] = home.path
        let output = try? BoundedSubprocess.capture(zsh, ["-c", "print -r -- ${ZDOTDIR:-$HOME}"],
                                                    environment: env, timeout: .seconds(2))
        guard let path = output?.trimmingCharacters(in: .whitespacesAndNewlines), path.hasPrefix("/") else {
            return home
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The user's login shell: `$SHELL` first, then the user record. Returns nil if it is not zsh / bash.
    public static func detectLoginShell(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> ShellIntegrationShell? {
        if let path = environment["SHELL"], let shell = ShellIntegrationShell(loginShellPath: path) { return shell }
        guard let entry = getpwuid(getuid()), let raw = entry.pointee.pw_shell else { return nil }
        return ShellIntegrationShell(loginShellPath: String(cString: raw))
    }

    public func hookURL(_ shell: ShellIntegrationShell) -> URL { home.appendingPathComponent(shell.hookRelativePath) }

    /// The path used to source the hook in a shell: written as `~/...` under the real HOME (shorter on screen when typed on the user's behalf), otherwise absolute.
    public func hookPathForShell(_ shell: ShellIntegrationShell) -> String {
        let path = hookURL(shell).standardizedFileURL.path
        let realHome = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        return path.hasPrefix(realHome + "/") ? "~" + path.dropFirst(realHome.count) : path
    }

    /// The files that get the two lines on install (symlinks unresolved; this is what the UI shows).
    public func installTargets(_ shell: ShellIntegrationShell) -> [URL] {
        switch shell {
        case .zsh:
            return [zshConfigDir.appendingPathComponent(".zshrc")]
        case .bash:
            let bashrc = home.appendingPathComponent(".bashrc")
            switch ShellRCEdit.bashLoginTarget(bashProfile: read(homeFile(".bash_profile")),
                                               bashLogin: read(homeFile(".bash_login")),
                                               profile: read(homeFile(".profile"))) {
            case .viaBashrc: return [bashrc]
            case .file(let name): return [bashrc, homeFile(name)]
            }
        }
    }

    /// The files checked on uninstall: every location we may have written to. Only our two lines are removed, so
    /// checking extra files is harmless, whereas missing one would leave stray lines (e.g. the user changed ZDOTDIR
    /// after installing, or a login file later gained a `source .bashrc`).
    public func uninstallTargets(_ shell: ShellIntegrationShell) -> [URL] {
        let all: [URL] = switch shell {
        case .zsh: [zshConfigDir.appendingPathComponent(".zshrc"), homeFile(".zshrc")]
        case .bash: [".bashrc", ".bash_profile", ".bash_login", ".profile"].map(homeFile)
        }
        var seen = Set<String>()
        return all.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// The backup sits next to the file being changed (after resolving symlinks).
    public func backupURL(for rc: URL) -> URL {
        rc.resolvingSymlinksInPath().appendingPathExtension("imux-backup")
    }

    public func status(_ shell: ShellIntegrationShell) -> Status {
        let hook = read(hookURL(shell))
        let referenced = installTargets(shell).map { scan($0, shell).references }
        if hook == nil, !referenced.contains(true) { return .notInstalled }
        guard let hook, !referenced.contains(false) else { return .partial }
        return .installed(outdated: hook != shell.hookFileContents)
    }

    /// Files with a reference the user wrote themselves (uninstall does not remove it).
    public func foreignReferences(_ shell: ShellIntegrationShell) -> [URL] {
        uninstallTargets(shell).filter { scan($0, shell).hasForeignReference }
    }

    /// Files with a line we wrote.
    public func ourLines(_ shell: ShellIntegrationShell) -> [URL] {
        uninstallTargets(shell).filter { scan($0, shell).hasOurLine }
    }

    /// Writes the hook file (always overwritten with this revision) and appends the line to each target file that lacks it.
    public func install(_ shell: ShellIntegrationShell) throws {
        let hook = hookURL(shell)
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(shell.hookFileContents.utf8).write(to: hook, options: .atomic)
        for rc in installTargets(shell) { try edit(rc) { ShellRCEdit.installing($0, shell: shell) } }
    }

    /// Removes our two lines from every location, plus the hook file. User-written references are kept (`foreignReferences`); the UI points them out.
    public func uninstall(_ shell: ShellIntegrationShell) throws {
        for rc in uninstallTargets(shell) { try edit(rc) { ShellRCEdit.uninstalling($0, shell: shell) } }
        let hook = hookURL(shell)
        if FileManager.default.fileExists(atPath: hook.path) { try FileManager.default.removeItem(at: hook) }
    }

    /// `/Users/x/.zshrc` → `~/.zshrc`, for display in the UI.
    public func displayPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        return path.hasPrefix(homePath + "/") ? "~" + path.dropFirst(homePath.count) : path
    }

    private func homeFile(_ name: String) -> URL { home.appendingPathComponent(name) }

    private func scan(_ url: URL, _ shell: ShellIntegrationShell) -> ShellRCEdit.Scan {
        ShellRCEdit.scan(read(url) ?? "", shell: shell)
    }

    /// - Write to the real file a symlink points to: an atomic write straight onto the path would turn the link
    ///   (dotfiles managed by stow or chezmoi) into a regular file.
    /// - Nothing is written or backed up when the content is unchanged: repeated install / uninstall leaves files alone.
    /// - Before changing an existing file, back it up to `<rc>.imux-backup` (overwriting the previous one: it is always
    ///   "the state before iMux's most recent change").
    /// - An atomic write replaces the inode, so the original permissions are restored afterwards (a 0600 rc must not become 0644).
    /// - If the file is empty after uninstalling and never had a backup (= iMux created it during install, e.g. the
    ///   `.bash_profile` created when none of the three bash login files existed) → delete it, back to the state before
    ///   install. A backup means the file existed before install, so an empty file is kept.
    private func edit(_ rc: URL, _ transform: (String) -> String) throws {
        let target = rc.resolvingSymlinksInPath()
        let original = read(target)
        let edited = transform(original ?? "")
        guard edited != (original ?? "") else { return }
        let fm = FileManager.default
        let backup = backupURL(for: rc)
        if edited.isEmpty, original != nil, !fm.fileExists(atPath: backup.path) {
            try fm.removeItem(at: target)
            return
        }
        let attributes = original == nil ? nil : try? fm.attributesOfItem(atPath: target.path)
        if original != nil {
            if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
            try fm.copyItem(at: target, to: backup)
        }
        try Data(edited.utf8).write(to: target, options: .atomic)
        if let permissions = attributes?[.posixPermissions] {
            try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path)
        }
    }

    private func read(_ url: URL) -> String? {
        guard let data = FileManager.default.contents(atPath: url.resolvingSymlinksInPath().path) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The shell integration hint at the top of the terminal area: whether it shows and which kind (entry point: `CommandBookBannerSlot`).
///
/// **Set up** (not installed). The criterion is "this person is really not using the hook"; if any condition is
/// uncertain, show nothing: a wrong hint annoys more than a late one:
/// - There are panes and **all** panes have an empty `@imux_exit`: the hook has never run in any shell. Looking at
///   the current pane's OSC 133 alone is not enough: it is cleared on every episode switch (`CommandMarks`), so a
///   pane just switched to also has "no data".
/// - It has not been dismissed. Dismissal is permanent; the entry point stays in "Settings" at the bottom of the sidebar.
///
/// **Update** (the hook file is an old revision). The new abilities an iMux upgrade brings (click-to-position cursor,
/// bold input) all live in the hook, so without an update "the feature does nothing", and nobody sees "hook is outdated"
/// unless they open the settings page. Only the hook file is replaced and the rc is untouched, so the banner can update
/// it in one click. Dismissal only applies to this hook revision (`dismissedUpdate` stores the hook fingerprint); a newer revision prompts again.
///
/// **Repair** (only partly installed): the rc file must be edited, so this points to the settings page where the user sees which files change. It shares the dismissal flag with "set up".
///
/// `status == nil` = not determined yet (or the login shell is neither zsh nor bash): show no hint.
public enum ShellIntegrationHint: Equatable, Sendable {
    case install
    case update
    case repair

    public static func kind(status: ShellIntegrationInstaller.Status?, dismissed: Bool, dismissedUpdate: Bool,
                            paneExits: [PaneExit?]?) -> ShellIntegrationHint? {
        switch status {
        case .notInstalled?:
            guard !dismissed, let paneExits, !paneExits.isEmpty, paneExits.allSatisfy({ $0 == nil }) else { return nil }
            return .install
        case .installed(outdated: true)?:
            return dismissedUpdate ? nil : .update
        case .partial?:
            return dismissed ? nil : .repair
        case .installed(outdated: false)?, nil:
            return nil
        }
    }

    /// Fingerprint of the hook file (FNV-1a 64, stable across processes; `hashValue` changes on every launch): dismissing the update hint only applies to this revision.
    public static func fingerprint(_ shell: ShellIntegrationShell) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in shell.hookFileContents.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
