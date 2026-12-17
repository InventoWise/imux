// As soon as the test process loads, point ZDOTDIR at a newly created empty temporary directory.
//
// Why isolate: in the tmux servers started by tests, the panes run the developer's login zsh. It keeps executed
// commands in memory and, on exit at teardown (kill-server → SIGHUP), appends them to
// ${ZDOTDIR:-$HOME}/.zsh_history. Measured 2026-09-17: of 1009 lines in the developer's ~/.zsh_history,
// 814 were commands typed by tests (counted one by one against the commands actually typed into panes under Tests/); SAVEHIST=1000
// (/etc/zshrc:18), so every line a test writes pushes out one real command.
// The criterion is in Tests/IMuxUITests/ShellHistoryIsolationTests.swift.
//
// Why change ZDOTDIR rather than HISTFILE: /etc/zshrc:16 unconditionally runs
// HISTFILE=${ZDOTDIR:-$HOME}/.zsh_history, so a HISTFILE in the environment would be overwritten.
//
// Why at load time, on the test process itself: there are about 20 places that start a tmux server (one Harness per UI test
// file, plus TmuxHarness and TmuxSocketReaper.runTmux), and the processes they spawn all
// inherit the test process's environment — either they set no environment, or they copy
// ProcessInfo.processInfo.environment and then change LANG / LC_*. Setting it once at the source covers everything, and a harness written later cannot miss it. swift-testing
// has no global setup hook and Swift has no load-time initialization, so we use a C constructor: it runs when the test bundle
// is loaded, before any test starts.
//
// Why an empty directory (measured on this machine): zsh in a pane no longer reads the developer's ~/.zshenv / .zprofile /
// .zshrc and only runs the startup files under /etc. PATH is still inherited from the test process (/etc/zprofile's path_helper
// only reorders it), so tmux, claude and node are all found; the prompt is fixed at the /etc/zshrc default;
// startup drops from 1.2–1.4 s to 0.06–0.17 s. Tests also no longer depend on each person's dotfiles.
//
// Side effect: TmuxDiscovery's `$SHELL -lc 'command -v tmux'` can no longer read ~/.zprofile /
// ~/.zshenv either. When tests are launched from an environment with an incomplete PATH (GUI, Xcode), an installation that only puts itself on PATH via those two files
// will not be found (measured on this machine: with a minimal PATH, MacPorts' port is not found), so if tmux is installed outside the
// fallback paths, set MUX_TMUX_PATH.
//
// Another side effect: the whole test process has just this one directory, so all test shells share one history — tests that ran first
// write into it at teardown, and zsh instances started later read it in at startup. A test that presses the up arrow at the prompt will recall commands typed by other tests;
// use `new-session -e ZDOTDIR=<its own empty directory>` (see the end-to-end test in RawEchoHintTests).
//
// zsh only: the HISTFILE assignment above lives in zsh's startup files.
//
// Per-session command history (hook revision 4, spec 2026-10-24-imux-per-session-history-design) has its own copy:
// a test shell that loads the real hook would write to ~/Library/Application Support/iMux/History/imux-ui-*/.
// Likewise IMUX_HISTORY_DIR is pointed at this temporary directory at the source (both the zsh and bash hooks honor it). When it holds files,
// the rmdir at teardown fails and the directory stays in TMPDIR: better to leave it than to over-delete.

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char zdotdir[PATH_MAX];

// If the isolated directory cannot be created, do not run: falling back to the default would let tests keep writing the developer's history.
static void die(const char *why) {
    fprintf(stderr, "iMux tests: cannot create the isolated ZDOTDIR (%s), aborting —"
                    "otherwise shells in tests would write to the developer's ~/.zsh_history\n", why);
    abort();
}

// Remove only the one file zsh normally leaves here, then rmdir. A shell that finishes writing history after teardown may
// recreate the file, in which case rmdir fails and the directory stays: better to leave it than to over-delete.
static void remove_zdotdir(void) {
    char history[PATH_MAX];
    int n = snprintf(history, sizeof history, "%s/.zsh_history", zdotdir);
    if (n > 0 && (size_t)n < sizeof history) unlink(history);
    rmdir(zdotdir);
}

__attribute__((constructor))
static void isolate_test_shell_history(void) {
    const char *tmp = getenv("TMPDIR");
    if (tmp == NULL || tmp[0] == '\0') tmp = "/tmp";
    const char *sep = tmp[strlen(tmp) - 1] == '/' ? "" : "/";
    int n = snprintf(zdotdir, sizeof zdotdir, "%s%simux-test-zdotdir.XXXXXX", tmp, sep);
    if (n < 0 || (size_t)n >= sizeof zdotdir) die("path too long");
    if (mkdtemp(zdotdir) == NULL) die(strerror(errno));
    if (setenv("ZDOTDIR", zdotdir, 1) != 0) die(strerror(errno));
    char history[PATH_MAX];
    n = snprintf(history, sizeof history, "%s/imux-history", zdotdir);
    if (n < 0 || (size_t)n >= sizeof history) die("path too long");
    if (setenv("IMUX_HISTORY_DIR", history, 1) != 0) die(strerror(errno));
    atexit(remove_zdotdir);
}
