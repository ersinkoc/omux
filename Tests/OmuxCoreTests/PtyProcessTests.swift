import XCTest
@testable import OmuxCore

/// A program on a pseudo-terminal with no window, as the session host runs agents. On Linux
/// too, where the host lives.
final class PtyProcessTests: XCTestCase {
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var code: Int32?
        func add(_ more: Data) { lock.lock(); data.append(more); lock.unlock() }
        func ended(_ status: Int32) { lock.lock(); code = status; lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
        var status: Int32? { lock.lock(); defer { lock.unlock() }; return code }
    }

    private func until(_ seconds: Double = 5, _ holds: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !holds(), Date() < end { Thread.sleep(forTimeInterval: 0.02) }
    }

    private func run(_ script: String, directory: String? = nil, size: PtyProcess.Size = .init(columns: 80, rows: 24)) throws -> (PtyProcess, Collected) {
        let out = Collected()
        let process = try PtyProcess(executable: "/bin/sh", arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                     directory: directory, size: size, onOutput: { out.add($0) }, onExit: { out.ended($0) })
        return (process, out)
    }

    func testOutputExitCodeAndFolder() throws {
        // Printing and exiting at once: the last words must still arrive, and before the exit.
        let (process, out) = try run("pwd; exit 7", directory: "/usr")
        defer { _ = process }
        until { out.status != nil && out.text.contains("/usr") }
        XCTAssertTrue(out.text.contains("/usr"), out.text)
        XCTAssertEqual(out.status, 7, "text=<\(out.text)>")
    }

    func testItIsARealTerminalOfTheGivenSize() throws {
        // /dev/tty opens only for a process with a controlling terminal.
        let (process, out) = try run(#"test -t 0 && echo is-a-tty; : < /dev/tty && echo has-controlling-tty; stty size"#, size: .init(columns: 132, rows: 43))
        defer { _ = process }
        until { out.status != nil && out.text.contains("43 132") }
        XCTAssertTrue(out.text.contains("is-a-tty"), out.text)
        XCTAssertTrue(out.text.contains("has-controlling-tty"), out.text)
        XCTAssertTrue(out.text.contains("43 132"), out.text)
    }

    func testTypingAndResizing() throws {
        let (process, out) = try run(#"read line; echo "got:$line"; read again; stty size"#)
        process.write("hello\n")
        until { out.text.contains("got:hello") }
        XCTAssertTrue(out.text.contains("got:hello"), out.text)
        process.resize(.init(columns: 100, rows: 30))
        process.write("\n")
        until { out.text.contains("30 100") }
        XCTAssertTrue(out.text.contains("30 100"), out.text)
    }

    func testHangingUpEndsTheProgram() throws {
        let (process, out) = try run("echo ready; sleep 60")
        until { out.text.contains("ready") }
        process.terminate()
        until { out.status != nil }
        XCTAssertEqual(out.status, 128 + 1, "ended by the hang-up signal")
    }

    /// The descriptor numbers open in this process.
    private func openDescriptors() -> Set<Int32> { Set((0..<Int32(1024)).filter { fcntl($0, F_GETFD) != -1 }) }

    func testAnEndedTerminalsResizeLeavesTheTerminalThatHasItsNumberNow() throws {
        // Once a program ends its terminal is closed, and the number goes to the next one.
        let flag = NSTemporaryDirectory() + "omux-pty-\(UInt32.random(in: 0...99999))"
        defer { unlink(flag) }
        let (ended, endedOut) = try run("printf ready; while [ ! -e \(flag) ]; do sleep 0.05; done")
        until { endedOut.text.contains("ready") }
        let before = openDescriptors()
        FileManager.default.createFile(atPath: flag, contents: nil)
        until { endedOut.status != nil && !before.subtracting(openDescriptors()).isEmpty }
        let (next, nextOut) = try run("trap 'stty size' WINCH; printf ready; while :; do sleep 0.05; done")
        defer { next.terminate() }
        until { nextOut.text.contains("ready") }
        ended.resize(.init(columns: 77, rows: 33))
        Thread.sleep(forTimeInterval: 0.1)
        next.resize(.init(columns: 99, rows: 49))
        until { nextOut.text.contains("49 99") }
        XCTAssertTrue(nextOut.text.contains("49 99"), nextOut.text)
        XCTAssertFalse(nextOut.text.contains("33 77"), "an ended terminal's resize reached the next one")
    }

    func testATerminalLetGoOfEarlyReadsNothingOnceItsProgramEnds() throws {
        // Letting go closes the terminal; its numbers go to whatever opens next, here a pipe.
        let flag = NSTemporaryDirectory() + "omux-pty-\(UInt32.random(in: 0...99999))"
        defer { unlink(flag) }
        let out = Collected()
        var before = openDescriptors()
        do {
            let process = try PtyProcess(executable: "/bin/sh", arguments: ["-c", "trap '' HUP; printf ready; while [ ! -e \(flag) ]; do sleep 0.05; done"],
                                         environment: ["PATH": "/usr/bin:/bin"], onOutput: { out.add($0) }, onExit: { out.ended($0) })
            until { out.text.contains("ready") }
            before = openDescriptors()
            _ = process
        }
        var freed: Set<Int32> = []
        until { freed = before.subtracting(openDescriptors()); return !freed.isEmpty }
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&ends), 0)
        // pipe() may take the freed numbers itself: both ends out of the way first.
        let (reader, writer) = (fcntl(ends[0], F_DUPFD, 900), fcntl(ends[1], F_DUPFD, 900))
        close(ends[0]); close(ends[1])
        for number in freed { dup2(reader, number) }
        _ = write(writer, "another file's bytes", 20)
        close(writer)
        FileManager.default.createFile(atPath: flag, contents: nil)
        until { out.status != nil }
        for number in freed { close(number) }
        close(reader)
        XCTAssertEqual(out.text, "ready", "a terminal let go of read a file that had taken its number")
    }

    /// Worker threads block nearly every signal, and a program inherits its starter's blocked
    /// signals. Started from one, as the host starts them, it must still hear a hang-up.
    func testAProgramStartedFromAWorkerThreadCanBeHungUpOn() throws {
        let out = Collected()
        let started = DispatchSemaphore(value: 0)
        final class Holder: @unchecked Sendable { var process: PtyProcess? }
        let holder = Holder()
        DispatchQueue(label: "worker").async {
            holder.process = try? PtyProcess(executable: "/bin/sh", arguments: ["-c", "echo ready; sleep 60"], environment: ["PATH": "/usr/bin:/bin"],
                                             onOutput: { out.add($0) }, onExit: { out.ended($0) })
            started.signal()
        }
        started.wait()
        until { out.text.contains("ready") }
        holder.process?.terminate()
        until { out.status != nil }
        XCTAssertEqual(out.status, 128 + 1)
    }

    func testAProgramThatIsNotThere() {
        XCTAssertThrowsError(try PtyProcess(executable: "/nonexistent/program", environment: [:], onOutput: { _ in }, onExit: { _ in }))
    }
}
