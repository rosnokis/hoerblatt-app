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
    }

    /// The first of some risky steps: from now on steps are written.
    static func begin(_ text: String) {
        tracing = true
        step(text)
    }

    /// One step: kept for the Einstellungen of this run (`recentSteps`), and between `begin` and `done` also written
    /// at once to the file (it survives the app being torn down right after).
    static func step(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        steps.append(f.string(from: Date()) + "  " + text)
        if steps.count > 60 { steps.removeFirst(steps.count - 60) }
        if tracing {
            try? (steps.joined(separator: "\n") + "\n").write(to: stepsURL, atomically: false, encoding: .utf8)
        }
    }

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
