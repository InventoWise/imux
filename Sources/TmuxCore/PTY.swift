import Darwin
import Foundation

public struct PTYPair: Sendable, Equatable {
    public let master: Int32
    public let slave: Int32
}

public enum PTYError: Error, Equatable {
    case openFailed(Int32)
    case termiosFailed(Int32)
    case notStarted
    case writeFailed(Int32)
}

public enum PTY {
    /// tmux control mode fails outright when there is no controlling terminal
    /// ("tcgetattr failed: Inappropriate ioctl for device"), so a pipe cannot be used.
    ///
    /// - Parameter raw: must be true for the control channel (suppresses command echo).
    ///   But to simulate "a program running in a real terminal" pass false: `cfmakeraw` turns off ONLCR,
    ///   so the bare LF in program output is no longer converted to CRLF, and the screen steps downward like a staircase.
    public static func open(rows: UInt16 = 24, cols: UInt16 = 80,
                            raw: Bool = true) throws -> PTYPair {
        var master: Int32 = 0
        var slave: Int32 = 0
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            throw PTYError.openFailed(errno)
        }
        do {
            if raw { try makeRaw(fd: slave) }
        } catch {
            close(master)
            close(slave)
            throw error
        }
        return PTYPair(master: master, slave: slave)
    }

    /// Turn off ECHO and canonical mode. Without this, the line discipline would echo every command we write back to
    /// the master, and the parser would read the text of the commands we sent ourselves.
    public static func makeRaw(fd: Int32) throws {
        var t = termios()
        guard tcgetattr(fd, &t) == 0 else { throw PTYError.termiosFailed(errno) }
        cfmakeraw(&t)
        guard tcsetattr(fd, TCSANOW, &t) == 0 else { throw PTYError.termiosFailed(errno) }
    }

    /// Write the whole string to the fd synchronously (handling partial writes).
    ///
    /// A command must be written synchronously in the same critical section as "registering the waiter". If the write were thrown into a detached
    /// Task, the write order of concurrent commands would differ from the registration order, the FIFO reply matching would be shifted at once,
    /// and the symptom is a command receiving someone else's response.
    public static func writeAll(fd: Int32, text: String) throws {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBufferPointer {
                Darwin.write(fd, $0.baseAddress!, $0.count)
            }
            guard written > 0 else { throw PTYError.writeFailed(errno) }
            offset += written
        }
    }

    public static func setSize(fd: Int32, rows: UInt16, cols: UInt16) throws {
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        guard ioctl(fd, TIOCSWINSZ, &ws) == 0 else { throw PTYError.termiosFailed(errno) }
    }
}
