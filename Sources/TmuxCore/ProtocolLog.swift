import os

/// Diagnostic log for the protocol layer: why the connection dropped and why a reply could not be matched, to be investigated afterwards.
///
/// Records only numbers, counts and reasons, **not the command text**: `TmuxInput.rawCommand` runs through the pipe,
/// and that is the bytes the user typed into the terminal verbatim (passwords included).
///
/// To view: `log show --predicate 'subsystem == "com.inventowise.imux"' --info --last 1h`
public enum ProtocolLog {
    public static let logger = Logger(subsystem: "com.inventowise.imux", category: "protocol")
}
