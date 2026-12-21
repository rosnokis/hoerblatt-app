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
    /// The field typed into lies in a sheet (Schrank, Einstellungen): the keyboard shows there, not in the main window –
    /// and the other way round (the answer field of the page keeps its keyboard below the sheet).
    @Published private(set) var targetInSheet = false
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
        let inSheet = ownKeyboardInSheet(field as? UIView)
        if inSheet != targetInSheet { targetInSheet = inSheet }
        guard !systemKeyboardWorks else { return }
        shift = !((field as? UIKeyInput)?.hasText ?? false)
        digits = false
        if !visible {
            // (written down while the keyboard is open: if the app hangs, the next start shows the steps)
            if !CrashLog.tracing { CrashLog.begin("Eigene Tastatur erscheint") } else { CrashLog.step("Eigene Tastatur erscheint") }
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
        // (a few steps after it are still written down)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            MainActor.assumeIsolated {
                if CrashLog.tracing && !OwnKeyboard.shared.visible { CrashLog.done("Tastatur zu") }
            }
        }
    }

    func setFrame(_ frame: CGRect?) {
        guard frame != frameInWindow else { return }
        CrashLog.step(frame == nil ? "Eigene Tastatur: Lage weg" : "Eigene Tastatur: Lage \(Int(frame?.minY ?? 0))")
        frameInWindow = frame
        NotificationCenter.default.post(name: OwnKeyboard.frameChanged, object: nil)
    }

    /// A sheet closed: if its field was still typed into, the keyboard goes too (else the next sheet would open with it).
    func sheetDisappeared() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let me = OwnKeyboard.shared
                guard me.targetInSheet, !(me.target?.isFirstResponder ?? false) else { return }
                me.target = nil
                me.hide()
            }
        }
    }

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
        // (a text field: as the return key does, through its delegate – `insertText` alone does not promise that. An
        // answer field only closes: a line break must never get into the answer)
        if let tf = target as? UITextField, tf.isFirstResponder {
            if tf.delegate?.textFieldShouldReturn?(tf) == nil { tf.insertText("\n") }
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
        // (a view that is always there: the sheet must notice its closing even while no keyboard shows)
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if keyboard.visible && inSheet == keyboard.targetInSheet {
                OwnKeyboardView(keyboard: keyboard)
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { report(geo.frame(in: .global)) }
                                .onChange(of: geo.frame(in: .global)) { _, new in report(new) }
                                .onDisappear { report(nil) }
                        }
                    )
                    .transition(.move(edge: .bottom))
            }
        }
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

    // (built from small parts with fixed types: one large expression was too much for the compiler on the iPad)
    private static let gap: CGFloat = 6
    private static let keyHeight: CGFloat = 54

    var body: some View {
        GeometryReader { geo in
            keys(unit: Self.unitFor(width: geo.size.width))
        }
        .frame(height: Self.keyHeight * 4 + Self.gap * 3 + 24)
        .padding(.bottom, 4)
        .background(Color(red: 0.82, green: 0.84, blue: 0.86).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.black.opacity(0.15)).frame(height: 0.5)
        }
    }

    private static func unitFor(width: CGFloat) -> CGFloat {
        let free: CGFloat = width - 24 - gap * 10
        let unit: CGFloat = free / 11
        // (the first layout pass can come with width 0)
        return Swift.max(CGFloat(10), Swift.min(CGFloat(76), unit))
    }

    private func keys(unit: CGFloat) -> some View {
        let rows: [[String]] = keyboard.digits ? Self.numbers : Self.letters
        return VStack(spacing: Self.gap) {
            letterRow(rows[0], unit: unit)
            letterRow(rows[1], unit: unit)
            thirdRow(rows[2], unit: unit)
            bottomRow(unit: unit)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 10)
    }

    private func letterRow(_ keys: [String], unit: CGFloat) -> some View {
        HStack(spacing: Self.gap) {
            ForEach(keys, id: \.self) { c in
                letterKey(c, unit: unit)
            }
        }
    }

    private func thirdRow(_ keys: [String], unit: CGFloat) -> some View {
        HStack(spacing: Self.gap) {
            shiftKey(unit: unit)
            ForEach(keys, id: \.self) { c in
                letterKey(c, unit: unit)
            }
            symbolKey("delete.left", units: 1.5, unit: unit) { keyboard.deleteBackward() }
                .accessibilityLabel("Löschen")
        }
    }

    private func shiftKey(unit: CGFloat) -> AnyView {
        if keyboard.digits {
            return AnyView(textKey("abc", units: 1.5, unit: unit) { keyboard.digits = false })
        }
        let symbol: String = keyboard.shift ? "shift.fill" : "shift"
        return AnyView(symbolKey(symbol, units: 1.5, unit: unit, lit: keyboard.shift) { keyboard.shift.toggle() })
    }

    private func bottomRow(unit: CGFloat) -> some View {
        let switchTitle: String = keyboard.digits ? "abc" : "123"
        return HStack(spacing: Self.gap) {
            textKey(switchTitle, units: 1.5, unit: unit) { keyboard.digits.toggle() }
            letterKey(",", unit: unit)
            letterKey(".", unit: unit)
            textKey(" ", units: 3.5, unit: unit) { keyboard.space() }
                .accessibilityLabel("Leerzeichen")
            letterKey("?", unit: unit)
            letterKey("!", unit: unit)
            doneKey(unit: unit)
        }
    }

    /// Width of a key over several units (it also covers the gaps between them).
    private func keyWidth(_ units: CGFloat, unit: CGFloat) -> CGFloat {
        let extra: CGFloat = Self.gap * Swift.max(0, units - 1)
        return unit * units + extra
    }

    private func letterKey(_ c: String, unit: CGFloat) -> some View {
        // ("ß" upper-cased is "SS": the key keeps showing ß)
        let upper: Bool = keyboard.shift && !keyboard.digits && c != "ß"
        let shown: String = upper ? c.uppercased() : c
        let face = Text(shown).font(.hb(26))
        return keyButton(face, width: unit, lit: false, done: false) { keyboard.type(c) }
    }

    private func textKey(_ title: String, units: CGFloat, unit: CGFloat, action: @escaping () -> Void) -> some View {
        let face = Text(title).font(.hb(20, weight: .semibold))
        return keyButton(face, width: keyWidth(units, unit: unit), lit: false, done: false, action: action)
    }

    private func symbolKey(_ name: String, units: CGFloat, unit: CGFloat, lit: Bool = false,
                           action: @escaping () -> Void) -> some View {
        let face = SwiftUI.Image(systemName: name).font(.system(size: 24))
        return keyButton(face, width: keyWidth(units, unit: unit), lit: lit, done: false, action: action)
    }

    private func doneKey(unit: CGFloat) -> some View {
        let face = HStack(spacing: 6) {
            SwiftUI.Image(systemName: "checkmark")
            Text("Fertig")
        }
        .font(.hb(20, weight: .semibold))
        return keyButton(face, width: keyWidth(2, unit: unit), lit: false, done: true) { keyboard.done() }
    }

    private func keyButton<F: View>(_ face: F, width: CGFloat, lit: Bool, done: Bool,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            face
                .frame(width: width, height: Self.keyHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(OwnKeyStyle(lit: lit, done: done))
    }
}

private struct OwnKeyStyle: ButtonStyle {
    let lit: Bool
    let done: Bool

    func makeBody(configuration: Configuration) -> some View {
        let blue = Color(red: 0.145, green: 0.388, blue: 0.922)
        let grey = Color(red: 0.62, green: 0.66, blue: 0.72)
        let ink = Color(red: 0.118, green: 0.161, blue: 0.231)
        var base: Color = lit ? grey : Color.white
        if done { base = blue }
        let pressed = Color(red: 0.7, green: 0.73, blue: 0.77)
        let fill: Color = configuration.isPressed ? pressed : base
        let text: Color = done ? Color.white : ink
        return configuration.label
            .foregroundColor(text)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(fill)
                    .shadow(color: Color.black.opacity(0.25), radius: 0, x: 0, y: 1)
            )
    }
}

/// The view lies in a presented sheet (not in the main window's own views).
@MainActor private func ownKeyboardInSheet(_ view: UIView?) -> Bool {
    guard let v = view, let root = v.window?.rootViewController else { return false }
    var vc: UIViewController? = root.presentedViewController
    while let p = vc {
        if v.isDescendant(of: p.view) { return true }
        vc = p.presentedViewController
    }
    return false
}
