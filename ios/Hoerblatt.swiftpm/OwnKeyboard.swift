import SwiftUI
import UIKit

// MARK: - The Hörblatt's own keyboard
//
// Since iPadOS 27, apps run from Swift Playgrounds get no on-screen keyboard: a text field takes the cursor, but the
// keyboard never comes (Apple Developer Forums, several reports, no fix yet). So the Hörblatt shows a keyboard of its
// own while a text field is being edited – answer fields (the teacher types a word) and the fields in the Schrank.
// The keys go straight to the field that has the cursor (UIKeyInput), so the field behaves as with Apple's keyboard.
// As soon as Apple's keyboard does appear (a later iPadOS), the own one stays away.

@MainActor
final class OwnKeyboard: ObservableObject {
    static let shared = OwnKeyboard()
    /// Posted when the keyboard's frame (window coordinates of the main window) changes, or it goes away.
    static let frameChanged = Notification.Name("HoerblattOwnKeyboardFrame")

    @Published private(set) var visible = false
    @Published var shift = false
    @Published var digits = false
    /// How many sheets with a keyboard of their own are open (the main window's keyboard then stays hidden).
    @Published private(set) var sheetHosts = 0
    /// Where the keyboard sits in the main window, while it is shown there.
    private(set) var frameInWindow: CGRect?
    /// Apple's keyboard came after all: the own keyboard is not needed any more.
    private(set) var systemKeyboardWorks = false

    private weak var target: UIResponder?
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        let begins = [UITextView.textDidBeginEditingNotification, UITextField.textDidBeginEditingNotification]
        for name in begins {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let object = note.object as? UIResponder
                MainActor.assumeIsolated { OwnKeyboard.shared.began(object) }
            })
        }
        let ends = [UITextView.textDidEndEditingNotification, UITextField.textDidEndEditingNotification]
        for name in ends {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let object = note.object as? UIResponder
                MainActor.assumeIsolated { OwnKeyboard.shared.ended(object) }
            })
        }
        observers.append(center.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil,
                                            queue: .main) { note in
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            MainActor.assumeIsolated { OwnKeyboard.shared.systemKeyboardShown(frame) }
        })
    }

    /// Starts watching the text fields (called once at app start).
    static func install() {
        _ = shared
    }

    private func began(_ object: UIResponder?) {
        guard let field = object, field is UIKeyInput else { return }
        target = field
        guard !systemKeyboardWorks else { return }
        shift = !((field as? UIKeyInput)?.hasText ?? false)
        digits = false
        if !visible {
            CrashLog.step("Eigene Tastatur erscheint")
            withAnimation(.easeOut(duration: 0.2)) { visible = true }
        }
    }

    private func ended(_ object: UIResponder?) {
        guard let field = object, field === target else { return }
        // (another field may take the cursor right away: then it stays)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let me = OwnKeyboard.shared
                if let t = me.target, t.isFirstResponder { return }
                me.target = nil
                me.hide()
            }
        }
    }

    private func systemKeyboardShown(_ frame: CGRect) {
        // (with a hardware keyboard iPadOS shows only a small bar – that is no keyboard to type on)
        guard frame.height > 150 else { return }
        CrashLog.step("Apples Tastatur ist da – eigene Tastatur nicht mehr nötig")
        systemKeyboardWorks = true
        hide()
    }

    private func hide() {
        guard visible else { return }
        CrashLog.step("Eigene Tastatur geht weg")
        withAnimation(.easeIn(duration: 0.15)) { visible = false }
        setFrame(nil)
    }

    func setFrame(_ frame: CGRect?) {
        guard frame != frameInWindow else { return }
        frameInWindow = frame
        NotificationCenter.default.post(name: OwnKeyboard.frameChanged, object: nil)
    }

    func sheetAppeared() { sheetHosts += 1 }
    func sheetDisappeared() { sheetHosts = max(0, sheetHosts - 1) }

    // MARK: Keys

    private var input: UIKeyInput? {
        guard let t = target, t.isFirstResponder else { return nil }
        return t as? UIKeyInput
    }

    func type(_ text: String) {
        guard let field = input else { hide(); return }
        let s = shift && text != "ß" ? text.uppercased() : text
        field.insertText(s)
        if shift { shift = false }
    }

    func space() {
        input?.insertText(" ")
    }

    func deleteBackward() {
        guard let field = input else { hide(); return }
        field.deleteBackward()
        if !field.hasText { shift = true }
    }

    /// The return key: a Schrank field takes the name (like Apple's „Fertig“), an answer field closes.
    func done() {
        if let field = input {
            field.insertText("\n")
        }
        if let t = target, t.isFirstResponder {
            t.resignFirstResponder()
        }
        target = nil
        hide()
    }
}

// MARK: - Showing it

extension View {
    /// The own keyboard at the bottom of the main window (over the page; the page scrolls the field above it).
    func ownKeyboardMain() -> some View {
        overlay(alignment: .bottom) { OwnKeyboardHost(inSheet: false) }
    }

    /// The own keyboard at the bottom of a sheet (the sheet's content moves up above it).
    func ownKeyboardSheet() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { OwnKeyboardHost(inSheet: true) }
    }
}

private struct OwnKeyboardHost: View {
    let inSheet: Bool
    @ObservedObject private var keyboard = OwnKeyboard.shared

    var body: some View {
        // (a view that is always there: the sheet must count itself even while no keyboard shows)
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if keyboard.visible && (inSheet || keyboard.sheetHosts == 0) {
                OwnKeyboardView(keyboard: keyboard)
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { report(geo.frame(in: .global)) }
                                .onChange(of: geo.frame(in: .global)) { report($0) }
                                .onDisappear { report(nil) }
                        }
                    )
                    .transition(.move(edge: .bottom))
            }
        }
        .onAppear { if inSheet { keyboard.sheetAppeared() } }
        .onDisappear { if inSheet { keyboard.sheetDisappeared() } }
    }

    private func report(_ frame: CGRect?) {
        guard !inSheet else { return }
        keyboard.setFrame(frame)
    }
}

private struct OwnKeyboardView: View {
    @ObservedObject var keyboard: OwnKeyboard

    private static let letters: [[String]] = [
        ["q", "w", "e", "r", "t", "z", "u", "i", "o", "p", "ü"],
        ["a", "s", "d", "f", "g", "h", "j", "k", "l", "ö", "ä"],
        ["y", "x", "c", "v", "b", "n", "m", "ß"],
    ]
    private static let numbers: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "="],
        ["+", "-", "·", ":", "/", "(", ")", "€", "%", "\"", "'"],
        ["&", "@", "#", "*", "<", ">", ";", "_"],
    ]

    var body: some View {
        GeometryReader { geo in
            let gap: CGFloat = 6
            let unit = min(76, (geo.size.width - 24 - gap * 10) / 11)
            let rows = keyboard.digits ? Self.numbers : Self.letters
            VStack(spacing: gap) {
                row(rows[0], unit: unit, gap: gap)
                row(rows[1], unit: unit, gap: gap)
                HStack(spacing: gap) {
                    if keyboard.digits {
                        key(width: unit * 1.5, gap: gap, units: 1.5) { keyboard.digits = false } label: {
                            Text("abc").font(.hb(20, weight: .semibold))
                        }
                    } else {
                        key(width: unit * 1.5, gap: gap, units: 1.5, lit: keyboard.shift) { keyboard.shift.toggle() } label: {
                            SwiftUI.Image(systemName: keyboard.shift ? "shift.fill" : "shift").font(.system(size: 24))
                        }
                    }
                    ForEach(rows[2], id: \.self) { c in
                        letterKey(c, unit: unit)
                    }
                    key(width: unit * 1.5, gap: gap, units: 1.5) { keyboard.deleteBackward() } label: {
                        SwiftUI.Image(systemName: "delete.left").font(.system(size: 24))
                    }
                    .accessibilityLabel("Löschen")
                }
                HStack(spacing: gap) {
                    key(width: unit * 1.5, gap: gap, units: 1.5) { keyboard.digits.toggle() } label: {
                        Text(keyboard.digits ? "abc" : "123").font(.hb(20, weight: .semibold))
                    }
                    letterKey(",", unit: unit)
                    letterKey(".", unit: unit)
                    key(width: unit * 3.5, gap: gap, units: 3.5) { keyboard.space() } label: {
                        Text(" ")
                    }
                    .accessibilityLabel("Leerzeichen")
                    letterKey("?", unit: unit)
                    letterKey("!", unit: unit)
                    key(width: unit * 2, gap: gap, units: 2, done: true) { keyboard.done() } label: {
                        HStack(spacing: 6) {
                            SwiftUI.Image(systemName: "checkmark")
                            Text("Fertig")
                        }
                        .font(.hb(20, weight: .semibold))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
        }
        .frame(height: 4 * 54 + 3 * 6 + 10 + 14)
        .padding(.bottom, 4)
        .background(Color(red: 0.82, green: 0.84, blue: 0.86).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.black.opacity(0.15)).frame(height: 0.5)
        }
    }

    private func row(_ keys: [String], unit: CGFloat, gap: CGFloat) -> some View {
        HStack(spacing: gap) {
            ForEach(keys, id: \.self) { c in
                letterKey(c, unit: unit)
            }
        }
    }

    private func letterKey(_ c: String, unit: CGFloat) -> some View {
        let shown = keyboard.shift && !keyboard.digits ? c.uppercased() : c
        return key(width: unit, gap: 0, units: 1) { keyboard.type(c) } label: {
            // ("ß" upper-cased is "SS": the key keeps showing ß)
            Text(c == "ß" ? "ß" : shown).font(.hb(26))
        }
    }

    private func key<L: View>(width: CGFloat, gap: CGFloat, units: CGFloat, lit: Bool = false, done: Bool = false,
                              action: @escaping () -> Void, @ViewBuilder label: () -> L) -> some View {
        // (a key over several units also covers the gaps between them)
        let w = width + gap * max(0, units - 1)
        return Button(action: action) {
            label()
                .frame(width: w, height: 54)
                .contentShape(Rectangle())
        }
        .buttonStyle(OwnKeyStyle(lit: lit, done: done))
    }
}

private struct OwnKeyStyle: ButtonStyle {
    let lit: Bool
    let done: Bool

    func makeBody(configuration: Configuration) -> some View {
        let base: Color = done ? Color(red: 37.0 / 255, green: 99.0 / 255, blue: 235.0 / 255)
            : (lit ? Color(red: 0.62, green: 0.66, blue: 0.72) : .white)
        configuration.label
            .foregroundColor(done ? .white : Color(red: 30.0 / 255, green: 41.0 / 255, blue: 59.0 / 255))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(configuration.isPressed ? Color(red: 0.7, green: 0.73, blue: 0.77) : base)
                    .shadow(color: Color.black.opacity(0.25), radius: 0, x: 0, y: 1)
            )
    }
}
