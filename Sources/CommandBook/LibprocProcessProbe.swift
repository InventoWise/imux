#if canImport(Darwin)
import Darwin
import Foundation

/// macOS process probing: libproc + sysctl, no child process.
///
/// Measured (2026-09-17): `ps -axo pid=,ppid=,user=,command=` takes 115–176 ms per run (967 processes);
/// here the full table takes 0.33–1.82 ms (648–871 processes), and with the candidates' argv / environment / cwd one full scan takes 0.68 ms.
/// A non-root caller only sees the current user's processes (871; at the same moment `ps` shows 873 with uid 501),
/// which is exactly the range the collector wants.
public struct LibprocProcessProbe: ProcessProbe {
    private let argMax: Int

    public init() {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        argMax = sysctl(&mib, 2, &value, &size, nil, 0) == 0 ? Int(value) : 1 << 20
    }

    public func summaries() throws -> [ProcessSummary] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { throw ProcessProbeError.listFailed }
        // New processes may appear between the two calls; leave some headroom.
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 256)
        let count = pids.withUnsafeMutableBytes {
            proc_listallpids($0.baseAddress, Int32($0.count))
        }
        guard count > 0 else { throw ProcessProbeError.listFailed }
        return pids.prefix(Int(count)).compactMap { $0 > 0 ? summary(pid: $0) : nil }
    }

    /// The environment of Apple platform binaries (/bin/zsh etc.) is invisible to other processes, in which case `path` is nil
    /// (measured 2026-09-18: zsh 31/31 invisible, node 46/46 visible).
    public func details(pid: Int32) -> ProcessDetails? {
        guard let (argv, environment) = arguments(pid: pid) else { return nil }
        let path = environment.first { $0.hasPrefix("PATH=") }.map { String($0.dropFirst(5)) }
        return ProcessDetails(argv: argv, path: path, cwd: workingDirectory(pid: pid))
    }

    private func summary(pid: pid_t) -> ProcessSummary? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let longName = Self.string(info.pbi_name, capacity: 2 * Int(MAXCOMLEN))
        return ProcessSummary(
            pid: pid, ppid: Int32(bitPattern: info.pbi_ppid),
            pgid: Int32(bitPattern: info.pbi_pgid), uid: info.pbi_uid,
            startedAt: Int64(info.pbi_start_tvsec),
            hasTTY: info.e_tdev != UInt32.max,   // NODEV is (dev_t)-1
            name: longName.isEmpty ? Self.string(info.pbi_comm, capacity: Int(MAXCOMLEN)) : longName)
    }

    /// Layout of `KERN_PROCARGS2`: argc (int32), exec path, some \0 alignment, argv…, envp…
    private func arguments(pid: pid_t) -> (argv: [String], environment: [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var buffer = [UInt8](repeating: 0, count: argMax)
        var size = argMax
        let status = buffer.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
        guard status == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }   // exec path
        while index < size, buffer[index] == 0 { index += 1 }   // alignment padding
        var strings: [String] = []
        var start = index
        while index < size {
            if buffer[index] == 0 {
                let string = String(decoding: buffer[start..<index], as: UTF8.self)
                if strings.count >= argc, string.isEmpty { break }   // end of the environment block
                strings.append(string)
                start = index + 1
            }
            index += 1
        }
        return (Array(strings.prefix(argc)), Array(strings.dropFirst(argc)))
    }

    private func workingDirectory(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = Self.string(info.pvi_cdir.vip_path, capacity: Int(MAXPATHLEN))
        return path.isEmpty ? nil : path
    }

    /// C fixed-length character array (a tuple in Swift) → String, stopping at the first \0.
    /// `ri_phys_footprint`: the figure Activity Monitor's "Memory" column and Xcode Memory Report use. RSS also counts shared pages,
    /// measured: iMux's own RSS 120 MB, footprint 59 MB (spec 2026-10-16-imux-memory-design §1).
    /// Readable for processes of the same user; returns nil if the process just exited or belongs to another user.
    public func footprint(pid: Int32) -> UInt64? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return status == 0 ? info.ri_phys_footprint : nil
    }

    private static func string<T>(_ tuple: T, capacity: Int) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix(capacity)
            let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
            return String(decoding: bytes[bytes.startIndex..<end], as: UTF8.self)
        }
    }
}

/// The boot time of this boot (`kern.boottime`, whole seconds). Used to judge whether a "running" record was left by the previous boot,
/// and decides the wording of the restart offer (spec §7.3).
public enum BootTime {
    public static func current() -> Date? {
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctl(&mib, 2, &value, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(value.tv_sec))
    }
}
#endif
