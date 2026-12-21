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
        crashLogPrepareStack()
        startWatchdog()
    }

    /// Watches the main thread from a thread of its own: does it answer for 3 s no more, the Hörblatt hangs. Then the
    /// last steps go to the file with a note, so the next start shows them (the teacher can only restart the app).
    private static func startWatchdog() {
        let thread = Thread {
            var hanging = false
            while true {
                let before = Date()
                Thread.sleep(forTimeInterval: 0.5)
                if Date().timeIntervalSince(before) > 2 {
                    // (this thread stood still too: the iPad had put the app to sleep in the background – no hang)
                    crashLogShared.beat()
                }
                DispatchQueue.main.async { crashLogShared.beat() }
                let silent = crashLogShared.silence()
                if silent > 3 && !hanging {
                    hanging = true
                    let text = crashLogShared.text() + "… danach reagierte das Hörblatt nicht mehr (hängt)\n"
                    try? text.write(to: stepsURL, atomically: false, encoding: .utf8)
                    // where the main thread is stuck: twice, 1 s apart (the same twice = it waits; else a loop)
                    let first = crashLogMainStack() ?? "(nicht lesbar)\n"
                    Thread.sleep(forTimeInterval: 1)
                    let second = crashLogMainStack() ?? "(nicht lesbar)\n"
                    let stack = "Hänger – hier steckte das Hörblatt:\n" + first + "\n1 s später:\n" + second
                    try? stack.write(to: exceptionURL, atomically: false, encoding: .utf8)
                } else if silent < 1 && hanging {
                    // (it went on after all: a short stall, no hang)
                    hanging = false
                    try? FileManager.default.removeItem(at: exceptionURL)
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
        lastText = text
        repeats = 0
        lastLine = clock.string(from: Date()) + "  " + text
        steps.append(lastLine)
        if steps.count > 60 { steps.removeFirst(steps.count - 60) }
        let all = steps.joined(separator: "\n") + "\n"
        crashLogShared.setText(all)
        if tracing {
            try? all.write(to: stepsURL, atomically: false, encoding: .utf8)
        }
    }

    /// (made once: making one for every step is slow)
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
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

// Where the main thread hangs: the watchdog sends it a signal, the main thread writes its own call stack into a file
// (`backtrace_symbols_fd` writes straight to the file, nothing is allocated). Only used once the app hangs anyway.
#if canImport(Darwin)
fileprivate var crashLogMainThread: pthread_t? = nil
fileprivate var crashLogStackFD: Int32 = -1
fileprivate let crashLogFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)

fileprivate func crashLogStackHandler(_ sig: Int32) {
    let fd = crashLogStackFD
    if fd < 0 { return }
    let n = backtrace(crashLogFrames, 128)
    backtrace_symbols_fd(crashLogFrames, n, fd)
}

/// On the main thread, at start.
fileprivate func crashLogPrepareStack() {
    crashLogMainThread = pthread_self()
    crashLogStackFD = -1
    crashLogFrames.initialize(repeating: nil, count: 128)
    signal(SIGUSR2, crashLogStackHandler)
}

/// On the watchdog thread: the main thread's call stack as text.
fileprivate func crashLogMainStack() -> String? {
    guard let main = crashLogMainThread else { return nil }
    let path = NSTemporaryDirectory() + "hoerblatt-stapel.txt"
    let fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0o644)
    if fd < 0 { return nil }
    crashLogStackFD = fd
    pthread_kill(main, SIGUSR2)
    Thread.sleep(forTimeInterval: 0.5)
    crashLogStackFD = -1
    close(fd)
    return try? String(contentsOfFile: path, encoding: .utf8)
}
#else
fileprivate func crashLogPrepareStack() {}
fileprivate func crashLogMainStack() -> String? { return nil }
#endif

// MARK: - Short form for QR codes

/// The report made short for QR codes: call stack lines without addresses and image ids ("3 AttributeGraph +68512",
/// "20 App PageCanvasAnswerField…update… +3692"), the app's name as "App" (no umlaut to scan).
func crashLogCompact(_ text: String) -> String {
    var out: [String] = []
    for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let parts = raw.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        // "<n> <image> 0x<address> <symbol or uuid> + <offset>"
        if parts.count >= 4, Int(parts[0]) != nil, parts[2].hasPrefix("0x") {
            var image = parts[1]
            if image.unicodeScalars.contains(where: { $0.value > 127 }) || image.hasPrefix("Ho") { image = "App" }
            var rest = Array(parts[3...])
            // an image id (UUID) instead of a name: only the offset counts
            if let first = rest.first, first.count == 36, first.filter({ $0 == "-" }).count == 4 { rest.removeFirst() }
            var symbol = rest.joined(separator: " ")
            symbol = symbol.replacingOccurrences(of: "$s9AppModule", with: "")
            symbol = symbol.replacingOccurrences(of: " + ", with: " +")
            if symbol.hasPrefix("+ ") { symbol = "+" + symbol.dropFirst(2) }
            // (the file's private tag in Swift names: long and the same everywhere)
            symbol = symbol.replacingOccurrences(of: "33_[0-9A-F]{32}LL", with: "~", options: .regularExpression)
            out.append(parts[0] + " " + image + " " + symbol)
        } else {
            out.append(String(raw))
        }
    }
    return out.joined(separator: "\n")
}

/// The text in parts for QR codes, each with "k/n" in front (cut at line ends where possible).
func crashLogQRParts(_ text: String, size: Int = 900) -> [String] {
    var parts: [String] = []
    var current = ""
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        var l = String(line)
        while l.count > size {
            if !current.isEmpty { parts.append(current); current = "" }
            parts.append(String(l.prefix(size)))
            l = String(l.dropFirst(size))
        }
        if current.count + l.count + 1 > size {
            parts.append(current)
            current = ""
        }
        current += (current.isEmpty ? "" : "\n") + l
    }
    if !current.isEmpty { parts.append(current) }
    let n = parts.count
    return parts.enumerated().map { "[\($0.offset + 1)/\(n)]\n" + $0.element }
}
