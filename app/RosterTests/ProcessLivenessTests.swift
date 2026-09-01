import XCTest

/// The pure parse of a KERN_PROCARGS2 buffer. The live sysctl/libproc path is
/// not exercised — only the argc / exec-path / argv / env splitting, which is
/// where the searchable command-line string is built.
final class ProcessLivenessTests: XCTestCase {

    /// Builds a KERN_PROCARGS2-shaped buffer: `argc` (little-endian Int32), the
    /// exec path, NUL padding, `argv.count` argv strings, then the environment.
    private func procArgs(
        execPath: String, argv: [String], env: [String]
    ) -> [UInt8] {
        var bytes: [UInt8] = []
        withUnsafeBytes(of: Int32(argv.count).littleEndian) {
            bytes.append(contentsOf: $0)
        }
        bytes.append(contentsOf: Array(execPath.utf8)); bytes.append(0)
        bytes.append(contentsOf: [0, 0, 0])                 // padding
        for arg in argv { bytes.append(contentsOf: Array(arg.utf8)); bytes.append(0) }
        for entry in env { bytes.append(contentsOf: Array(entry.utf8)); bytes.append(0) }
        return bytes
    }

    func testParseArgumentsStopsBeforeTheEnvironment() {
        // A plain login shell whose inherited PATH mentions ~/.claude — the
        // near-universal case on a Claude Code user's machine, with no `claude`
        // process actually running.
        let buffer = procArgs(
            execPath: "/bin/zsh",
            argv: ["-zsh"],
            env: ["PATH=/Users/me/.claude/local/bin:/usr/bin", "PWD=/repo"]
        )
        let parsed = ProcessLiveness.parseArguments(from: buffer)
        XCTAssertEqual(parsed, "/bin/zsh -zsh")
        // The environment must not leak into the searchable string, or a shell
        // that merely inherited a claude-flavoured PATH would look like a live
        // `claude` CLI and keep a dead desk alive.
        XCTAssertFalse(
            parsed?.contains("claude") ?? true,
            "the environment block must not be searched"
        )
    }

    func testParseArgumentsStillFindsARealCLI() {
        let buffer = procArgs(
            execPath: "/Users/me/.claude/local/claude",
            argv: ["claude", "--resume"],
            env: ["PWD=/repo"]
        )
        XCTAssertTrue(
            ProcessLiveness.parseArguments(from: buffer)?.contains("claude") ?? false,
            "a real claude process is still detected"
        )
    }
}
