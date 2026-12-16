import Foundation

// A trace for crashes the teacher cannot describe: Swift Playgrounds sometimes closes without any message.
// Risky steps (e.g. opening the keyboard) are written to Documents/Hoerblatt-Spur.txt as they happen; an Objective-C
// exception is written to Documents/Hoerblatt-Absturz.txt. On the next start the Einstellungen show both
// (Fehlersuche), when the last run stopped in the middle of such steps. Nothing leaves the iPad; no answers are written.

enum CrashLog {
    /// The steps of the run before, when it stopped in the middle of them (nil: nothing to report).
    private(set) static var previousSteps: [String]? = nil
    /// An exception of the run before (name, reason, where).
    private(set) static var previousException: String? = nil

    private static var steps: [String] = []
    private static var installed = false
    /// Between `begin` and `done`: steps are written.
    private(set) static var tracing = false

    private static var folder: URL {
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    }
    fileprivate static var stepsURL: URL { return folder.appendingPathComponent("Hoerblatt-Spur.txt") }
    fileprivate static var exceptionURL: URL { return folder.appendingPathComponent("Hoerblatt-Absturz.txt") }

    /// Once at start: reads what the run before left, then starts a new trace.
    static func install() {
        if installed { return }
        installed = true
        if let text = try? String(contentsOf: stepsURL, encoding: .utf8) {
            let lines = text.split(separator: "\n").map(String.init)
            if let last = lines.last, !last.hasSuffix(crashLogDone) { previousSteps = Array(lines.suffix(20)) }
        }
        if let text = try? String(contentsOf: exceptionURL, encoding: .utf8), !text.isEmpty {
            previousException = text
        }
        try? FileManager.default.removeItem(at: stepsURL)
        try? FileManager.default.removeItem(at: exceptionURL)
        crashLogPreviousHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(crashLogExceptionHandler)
        startWatchdog()
    }

    /// Watches the main thread from a thread of its own: does it answer for 3 s no more, the Hörblatt hangs. Then the
    /// last steps go to the file with a note, so the next start shows them (the teacher can only restart the app).
    private static func startWatchdog() {
        let thread = Thread {
            var hanging = false
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                DispatchQueue.main.async { crashLogShared.beat() }
                let silent = crashLogShared.silence()
                if silent > 3 && !hanging {
                    hanging = true
                    let text = crashLogShared.text() + "… danach reagierte das Hörblatt nicht mehr (hängt)\n"
                    try? text.write(to: stepsURL, atomically: false, encoding: .utf8)
                } else if silent < 1 && hanging {
                    // (it went on after all: a short stall, no hang)
                    hanging = false
                    let text = crashLogShared.text() + "… nach einer Pause ging es weiter " + crashLogDone + "\n"
                    try? text.write(to: stepsURL, atomically: false, encoding: .utf8)
                }
            }
        }
        thread.name = "Hoerblatt-Waechter"
        thread.start()
    }

    /// The first of some risky steps: from now on steps are written.
    static func begin(_ text: String) {
        tracing = true
        step(text)
    }

    /// One step: kept for the Einstellungen of this run (`recentSteps`), and between `begin` and `done` also written
    /// at once to the file (it survives the app being torn down right after).
    static func step(_ text: String) {
        // the same step again and again (a loop?): one line with a count, written now and then
        if text == lastText, let last = steps.indices.last {
            repeats += 1
            steps[last] = lastLine + " (×\(repeats + 1))"
            crashLogShared.setText(steps.joined(separator: "\n") + "\n")
            if tracing && repeats % 25 == 0 {
                try? (steps.joined(separator: "\n") + "\n").write(to: stepsURL, atomically: false, encoding: .utf8)
            }
            return
        }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        lastText = text
        repeats = 0
        lastLine = f.string(from: Date()) + "  " + text
        steps.append(lastLine)
        if steps.count > 60 { steps.removeFirst(steps.count - 60) }
        let all = steps.joined(separator: "\n") + "\n"
        crashLogShared.setText(all)
        if tracing {
            try? all.write(to: stepsURL, atomically: false, encoding: .utf8)
        }
    }

    private static var lastText = ""
    private static var lastLine = ""
    private static var repeats = 0

    /// The steps of this run (newest last), for the Einstellungen.
    static var recentSteps: [String] { return steps }

    /// The risky steps went through.
    static func done(_ text: String) {
        step(text + " " + crashLogDone)
        tracing = false
    }

    /// The teacher has read it.
    static func clear() {
        previousSteps = nil
        previousException = nil
    }
}

fileprivate let crashLogDone = "– fertig"

fileprivate var crashLogPreviousHandler: (@convention(c) (NSException) -> Void)? = nil

fileprivate func crashLogExceptionHandler(_ e: NSException) {
    let symbols = e.callStackSymbols.prefix(30).joined(separator: "\n")
    let text = e.name.rawValue + "\n" + (e.reason ?? "") + "\n\n" + symbols + "\n"
    try? text.write(to: CrashLog.exceptionURL, atomically: false, encoding: .utf8)
    crashLogPreviousHandler?(e)
}

/// What the watchdog thread may read: the steps so far and when the main thread last answered (behind a lock).
fileprivate final class CrashLogShared {
    private let lock = NSLock()
    private var steps = ""
    private var lastBeat = Date()

    func setText(_ text: String) {
        lock.lock(); steps = text; lock.unlock()
    }

    func text() -> String {
        lock.lock(); defer { lock.unlock() }
        return steps
    }

    func beat() {
        lock.lock(); lastBeat = Date(); lock.unlock()
    }

    func silence() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastBeat)
    }
}

fileprivate let crashLogShared = CrashLogShared()
