import Darwin
import Foundation

/// "Is anyone actually running in this folder?" — answered with libproc:
/// the user's processes, their working directories, and a peek at their
/// command lines. No sandbox makes this possible, the same trade-off
/// that lets Roster install hooks.
///
/// This is what turns "the transcript is warm, the session is probably
/// open" into a fact: a desk only counts as occupied while a process
/// that looks like the provider's CLI sits in that desk's folder.
/// Cursor is the one provider this cannot cover — its hooks come from
/// the IDE, whose processes don't live in the workspace folder.
enum ProcessLiveness {

    /// One pass over the process table, taken once per scan and queried
    /// many times. `entries` empty means the pass FAILED (libproc said
    /// nothing) — callers must then skip retirement: an unreadable
    /// process table never proves anybody's death.
    struct Snapshot {
        let entries: [(cwd: String, commandLine: String)]

        func contains(_ provider: ProviderKind, at path: String) -> Bool {
            let target = URL(fileURLWithPath: path)
                .resolvingSymlinksInPath().path
            return entries.contains {
                $0.cwd == target && $0.commandLine.contains(provider.processToken)
            }
        }
    }

    static func snapshot() -> Snapshot {
        var entries: [(String, String)] = []
        for pid in allPIDs() {
            // Other users' processes answer neither call; skipping them
            // is correct — agents run as the user.
            guard let cwd = workingDirectory(of: pid),
                  let commandLine = commandLine(of: pid)
            else { continue }
            entries.append((
                URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path,
                commandLine
            ))
        }
        return Snapshot(entries: entries)
    }

    // ── libproc plumbing ────────────────────────────────────────────────

    private static func allPIDs() -> [pid_t] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        // Headroom: processes can appear between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(capacity) * 2)
        let filled = proc_listallpids(
            &pids, Int32(pids.count * MemoryLayout<pid_t>.size)
        )
        guard filled > 0 else { return [] }
        return Array(pids.prefix(Int(filled)))
    }

    /// The process's current working directory, via PROC_PIDVNODEPATHINFO.
    private static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size
        else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
    }

    /// Exec path and arguments glued into one searchable string
    /// (KERN_PROCARGS2: an argc header, then NUL-separated strings).
    private static func commandLine(of pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parseArguments(from: buffer)
    }

    /// Exec path + argv from a KERN_PROCARGS2 buffer — stopping BEFORE the
    /// environment. The layout is `argc` (Int32), the exec path, NUL padding,
    /// then exactly `argc` argv strings, and only *then* the environment block.
    /// The environment must not be part of the searchable string: a shell that
    /// merely inherited `PATH=…/.claude/…` (near-universal once Claude Code is
    /// installed) is not a `claude` process, and matching its env would keep
    /// dead desks alive and resurrect just-quit sessions — the exact "hearsay"
    /// this type exists to rule out. The previous version mapped every NUL to a
    /// space and returned the whole remainder, so it searched envp too.
    static func parseArguments(from buffer: [UInt8]) -> String? {
        let headerSize = MemoryLayout<Int32>.size
        guard buffer.count > headerSize else { return nil }
        // argc is a little-endian Int32 (every Apple platform is little-endian).
        let argc = Int(buffer[0]) | Int(buffer[1]) << 8
            | Int(buffer[2]) << 16 | Int(buffer[3]) << 24
        var index = headerSize
        let end = buffer.count
        func nextString() -> String? {
            guard index < end else { return nil }
            var stop = index
            while stop < end, buffer[stop] != 0 { stop += 1 }
            defer { index = stop + 1 }
            return String(decoding: buffer[index..<stop], as: UTF8.self)
        }
        guard let execPath = nextString() else { return nil }
        while index < end, buffer[index] == 0 { index += 1 }   // skip NUL padding
        var parts = [execPath]
        var remaining = max(0, argc)
        while remaining > 0, let argument = nextString() {
            parts.append(argument)
            remaining -= 1
        }
        return parts.joined(separator: " ")
    }
}
