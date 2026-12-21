import SwiftUI
import UIKit
import PencilKit
import Combine

// The page on screen. A UIScrollView zooms one content view that is exactly as big as the page image
// (1 point = 1 page pixel), so words, gaps, answers and pen strokes use the model's pixel rectangles as they are.
// Layers from bottom to top: photo, overlay (marks, gaps, outlines, read-aloud light), pen canvas, answer fields.

struct PageCanvas: UIViewRepresentable {
    @ObservedObject var controller: PageController
    @ObservedObject var app: AppState
    /// The half the tools act on (teal frame when two pages lie side by side).
    var isActive: Bool
    /// Called on any touch, so this half becomes the active one.
    var onActivate: () -> Void

    /// Keeps the UIKit view between SwiftUI updates.
    final class Coordinator {
        weak var view: PageCanvasHostView?
    }

    func makeCoordinator() -> Coordinator {
        return Coordinator()
    }

    func makeUIView(context: Context) -> PageCanvasHostView {
        let view = PageCanvasHostView(frame: .zero)
        context.coordinator.view = view
        view.configure(controller: controller, app: app, isActive: isActive, onActivate: onActivate)
        return view
    }

    func updateUIView(_ uiView: PageCanvasHostView, context: Context) {
        context.coordinator.view = uiView
        uiView.configure(controller: controller, app: app, isActive: isActive, onActivate: onActivate)
    }

    static func dismantleUIView(_ uiView: PageCanvasHostView, coordinator: Coordinator) {
        uiView.tearDown()
        coordinator.view = nil
    }
}

// MARK: - The UIKit view

/// Scroll view, page layers, gestures. Delegate of the scroll view, the pen canvas and the answer fields
/// (all three are scroll views, so the scroll callbacks check which one is meant).
final class PageCanvasHostView: UIView, PKCanvasViewDelegate, UIGestureRecognizerDelegate, UITextViewDelegate {
    private let scroller = UIScrollView()
    private let contentView = UIView()
    private let imageView = UIImageView()
    private let overlay = PageCanvasOverlayView(frame: .zero)
    private let canvas = PKCanvasView()
    private let fieldLayer = PageCanvasPassThroughView(frame: .zero)
    /// The marker swipe under the finger, before the controller decides what it marks.
    private let previewLayer = CAShapeLayer()
    private let tapGesture = UITapGestureRecognizer(target: nil, action: nil)
    private let markPan = UIPanGestureRecognizer(target: nil, action: nil)
    /// Markieren: finger held still on a word opens the word lens.
    private let lensPress = UILongPressGestureRecognizer(target: nil, action: nil)
    /// Finger held on a word of a spoken answer (Wort, Satz, Sprechen): that word is spoken anew.
    private let answerPress = UILongPressGestureRecognizer(target: nil, action: nil)

    private var controller: PageController?
    private var app: AppState?
    private var isActivePage = false
    private var onActivate: () -> Void = {}
    private var controllerSink: AnyCancellable?
    private var appSink: AnyCancellable?
    private var listenerSink: AnyCancellable?

    private var pageSize = CGSize(width: 1, height: 1)
    private var textHeight: CGFloat = 20
    /// Start view (page width fills the view) still to be set once the view has a size.
    private var needsFit = true
    private var lastLayoutSize = CGSize.zero
    private var fitWidthScale: CGFloat = 1
    /// Keyboard frame in screen coordinates while it is shown.
    private var keyboardScreenFrame: CGRect?
    private var keyboardOverlap: CGFloat = 0
    /// The field the Hörblatt listens into, and its text when last shown (the page follows the spoken text).
    private var listeningField: UUID? = nil
    private var listeningText = ""
    /// The word spoken anew or the place between words (page coordinates); empty: the end of the text.
    private var listeningPlace: [CGRect] = []
    /// Opening the keyboard is waiting for the next turn of the main loop.
    private var focusScheduled = false

    private var overlayKey: PageCanvasOverlayKey?
    private var toolKey: PageCanvasToolKey?
    private var fields: [UUID: PageCanvasAnswerField] = [:]
    /// Word places of each answer (for the outlines), with the answer's state they belong to.
    private var answerWordCache: [UUID: (key: String, rects: [CGRect])] = [:]
    private var answerPaintCache: [UUID: (key: String, paint: [(rect: CGRect, color: MarkColor)])] = [:]
    private var fieldOrder: [UUID] = []

    /// The controller's drawing as last seen, and the bytes this view last sent or loaded:
    /// only a change made elsewhere (undo) is loaded back into the canvas.
    private var seenDrawing = Data()
    private var sentDrawing = Data()
    private var loadingDrawing = false
    /// The eraser took a stroke during the current touch (then the tap must not erase more).
    private var inkChangedInTouch = false
    /// The touch stopped a moving page: that is no tap on a word.
    private var touchStoppedScroll = false

    // Marker swipe (page pixels, plus the length in screen points for the speed)
    private var markSwipeActive = false
    private var markPoints: [CGPoint] = []
    private var markStartWord: Int?
    private var markMulti = false
    private var markTouched: [Int] = []
    private var markAdding = true
    private let previewMarkId = UUID()

    override init(frame: CGRect) {
        super.init(frame: frame)
        build()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    private func build() {
        backgroundColor = .clear
        clipsToBounds = true
        // ink, marks and answers keep their printed colours in dark mode
        overrideUserInterfaceStyle = .light

        scroller.frame = bounds
        scroller.delegate = self
        scroller.contentInsetAdjustmentBehavior = .never
        // the pen and the marker start at once instead of waiting whether the page scrolls
        scroller.delaysContentTouches = false
        scroller.bouncesZoom = true
        scroller.scrollsToTop = false
        scroller.backgroundColor = .clear
        scroller.isMultipleTouchEnabled = true
        addSubview(scroller)

        contentView.backgroundColor = .white
        contentView.isMultipleTouchEnabled = true
        scroller.addSubview(contentView)

        imageView.contentMode = .scaleToFill
        imageView.isUserInteractionEnabled = false
        contentView.addSubview(imageView)

        overlay.isUserInteractionEnabled = false
        contentView.addSubview(overlay)
        previewLayer.fillColor = nil
        previewLayer.strokeColor = nil
        overlay.layer.addSublayer(previewLayer)

        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.drawingPolicy = .anyInput
        canvas.isScrollEnabled = false
        canvas.minimumZoomScale = 1
        canvas.maximumZoomScale = 1
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.showsVerticalScrollIndicator = false
        canvas.showsHorizontalScrollIndicator = false
        canvas.scrollsToTop = false
        canvas.isMultipleTouchEnabled = true
        canvas.isUserInteractionEnabled = false
        canvas.delegate = self
        contentView.addSubview(canvas)

        fieldLayer.backgroundColor = .clear
        fieldLayer.isMultipleTouchEnabled = true
        contentView.addSubview(fieldLayer)

        tapGesture.addTarget(self, action: #selector(handleTap(_:)))
        // the pen canvas and the eraser still get the touch
        tapGesture.cancelsTouchesInView = false
        tapGesture.delaysTouchesEnded = false
        tapGesture.delegate = self
        scroller.addGestureRecognizer(tapGesture)

        markPan.addTarget(self, action: #selector(handleMarkPan(_:)))
        markPan.minimumNumberOfTouches = 1
        markPan.maximumNumberOfTouches = 1
        markPan.delegate = self
        markPan.isEnabled = false
        scroller.addGestureRecognizer(markPan)

        lensPress.addTarget(self, action: #selector(handleLensPress(_:)))
        lensPress.minimumPressDuration = 0.45
        lensPress.allowableMovement = 12
        lensPress.delegate = self
        lensPress.isEnabled = false
        scroller.addGestureRecognizer(lensPress)
        // a finger that moves before the lens opens is a swipe
        markPan.require(toFail: lensPress)

        answerPress.addTarget(self, action: #selector(handleAnswerPress(_:)))
        answerPress.minimumPressDuration = 0.5
        answerPress.allowableMovement = 12
        answerPress.delegate = self
        answerPress.isEnabled = false
        scroller.addGestureRecognizer(answerPress)

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidShow(_:)),
                                               name: UIResponder.keyboardDidShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(ownKeyboardChanged(_:)),
                                               name: OwnKeyboard.frameChanged, object: nil)
    }

    /// The Hörblatt's own keyboard came or went (OwnKeyboard.swift): keep the field above it.
    @objc private func ownKeyboardChanged(_ note: Notification) {
        updateKeyboardOverlap()
        if keyboardOverlap > 0, let f = editingField() { revealField(f) }
    }

    @objc private func keyboardDidShow(_ note: Notification) {
        let r = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
        CrashLog.step("Tastatur ist da: \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))")
    }

    // MARK: - SwiftUI side

    func configure(controller: PageController, app: AppState, isActive: Bool, onActivate: @escaping () -> Void) {
        if CrashLog.tracing { CrashLog.step("Seite wird von SwiftUI aufgefrischt") }
        self.onActivate = onActivate
        isActivePage = isActive
        if self.app !== app {
            self.app = app
            // (SwiftUI does not see the listener's changes through the app)
            appSink = app.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.applyState() }
            listenerSink = app.listener.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.applyState() }
            toolKey = nil
            overlayKey = nil
        }
        if self.controller !== controller {
            bind(controller)
        }
        applyState()
    }

    func tearDown() {
        controllerSink?.cancel()
        appSink?.cancel()
        listenerSink?.cancel()
        controllerSink = nil
        appSink = nil
        listenerSink = nil
        // (no controller any more: closing the keyboard below must not change the page)
        controller = nil
        app = nil
        endMarkSwipe()
        for f in fields.values where f.textView.isFirstResponder {
            pageCanvasResignLater(f.textView)
        }
        imageView.image = nil
        NotificationCenter.default.removeObserver(self)
    }

    /// A new page in this view: image, sizes, ink and fields start fresh.
    private func bind(_ c: PageController) {
        controller = c
        controllerSink = c.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyState() }
        endMarkSwipe()
        for f in fields.values {
            pageCanvasRemoveLater(f)
        }
        fields = [:]
        fieldOrder = []
        overlayKey = nil
        toolKey = nil

        let ps = pageSizeOf(c)
        pageSize = ps
        textHeight = pageCanvasTextHeight(c.page)
        // frames are set at zoom 1, the scroll view scales them afterwards
        scroller.minimumZoomScale = min(scroller.minimumZoomScale, 1)
        scroller.maximumZoomScale = max(scroller.maximumZoomScale, 1)
        scroller.zoomScale = 1
        let pageRect = CGRect(origin: .zero, size: ps)
        contentView.frame = pageRect
        imageView.frame = pageRect
        imageView.image = c.image
        overlay.frame = pageRect
        overlay.limitScale(for: ps)
        previewLayer.frame = overlay.bounds
        previewLayer.path = nil
        canvas.frame = pageRect
        canvas.contentSize = ps
        fieldLayer.frame = pageRect
        scroller.contentSize = ps

        seenDrawing = c.page.drawing
        loadDrawing(c.page.drawing)
        overlay.setNeedsDisplay()

        needsFit = true
        if bounds.width > 1 && bounds.height > 1 {
            fit(reset: true)
        }
    }

    // MARK: - Following the controller and the app

    /// Brings everything in line with the controller and the app; cheap when nothing changed.
    private func applyState() {
        guard let c = controller, let a = app else { return }
        if CrashLog.tracing { CrashLog.step("Seite folgt dem Zustand") }
        let mode = a.mode
        let s = a.settings
        let th = pageCanvasTextHeight(c.page)
        textHeight = th
        applyTool(mode: mode, settings: s, textHeight: th)
        // (speaking a word anew belongs to "Sprechen": not when the teacher has hidden it)
        let pressOn = (mode == .wort || mode == .satz || mode == .sprechen) && s.shows(.sprechen)
        if answerPress.isEnabled != pressOn { answerPress.isEnabled = pressOn }
        applyOverlay(c, settings: s, mode: mode, textHeight: th)
        applyFields(c, a, mode: mode, textHeight: th)
        applyDrawing(c)
        updateActiveFrame()
    }

    private func applyTool(mode: Mode, settings s: AppSettings, textHeight th: CGFloat) {
        let width = min(25, max(3, th * 0.14))
        let key = PageCanvasToolKey(mode: mode, pen: s.penColor, width: width)
        if let old = toolKey, old == key { return }
        let modeChanged = toolKey?.mode != mode
        toolKey = key
        // typing belongs to "Sprechen": another tool closes the keyboard
        if modeChanged && mode != .sprechen, let f = editingField() {
            pageCanvasResignLater(f.textView)
        }
        switch mode {
        case .stift:
            canvas.tool = PKInkingTool(.pen, color: s.penColor.ink, width: width)
            canvas.isUserInteractionEnabled = true
        case .radieren:
            canvas.tool = PKEraserTool(.vector)
            canvas.isUserInteractionEnabled = true
        case .wort, .satz, .sprechen, .markieren:
            canvas.isUserInteractionEnabled = false
        }
        // one finger draws, marks or erases there; the page then moves with two fingers
        let oneFingerWorks = mode == .markieren || mode == .stift || mode == .radieren
        scroller.panGestureRecognizer.minimumNumberOfTouches = oneFingerWorks ? 2 : 1
        markPan.isEnabled = mode == .markieren
        lensPress.isEnabled = mode == .markieren
        if mode != .markieren { endMarkSwipe() }
    }

    private func applyOverlay(_ c: PageController, settings s: AppSettings, mode: Mode, textHeight th: CGFloat) {
        // outlines help finding words to listen to (as in the web version: only in Wort and Satz)
        let hints = s.outlines && (mode == .wort || mode == .satz)
        let key = PageCanvasOverlayKey(words: c.page.words, boxes: c.page.boxes, gaps: c.page.gaps,
                                       marks: c.page.marks, flash: c.flash, flashWord: c.flashWord, hints: hints,
                                       boxesTogether: s.boxesTogether, markGaps: s.markGaps, textHeight: th)
        var onlyFlash = false
        var dirty = CGRect.null
        if let old = overlayKey {
            if old == key { return }
            var probe = old
            probe.flash = key.flash
            probe.flashWord = key.flashWord
            if probe == key {
                onlyFlash = true
                for r in old.flash + old.flashWord { dirty = dirty.union(r) }
                for r in key.flash + key.flashWord { dirty = dirty.union(r) }
            }
        }
        overlayKey = key
        overlay.textHeight = th
        overlay.flash = c.flash
        overlay.flashWord = c.flashWord
        if onlyFlash {
            // (redrawing the whole page for the light while reading would be wasted work)
            if !dirty.isNull {
                let pad = max(8, th * 0.5)
                overlay.setNeedsDisplay(dirty.insetBy(dx: -pad, dy: -pad))
            }
            return
        }

        let reading = c.reading
        var marks: [PageCanvasMarkPaint] = []
        for m in c.page.marks {
            if let r = reading.markRect(m) {
                marks.append(PageCanvasMarkPaint(rect: r, color: m.color.fill))
            }
        }
        overlay.marks = marks

        var gapRects: [CGRect] = []
        if s.markGaps {
            for g in c.page.gaps {
                switch g.kind {
                case .line:
                    // the rect ends on the writing line; a little below it the line stays visible inside
                    for r in [g.rect] + (g.more ?? []) {
                        gapRects.append(CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height + th * 0.08))
                    }
                case .box:
                    gapRects.append(g.rect)
                case .check:
                    // crossed with the pen: purple means "speak here", so a check box stays as printed
                    break
                }
            }
        }
        overlay.gapRects = gapRects

        var wordRects: [CGRect] = []
        var boxRects: [CGRect] = []
        if hints {
            let pad = th * 0.08
            for w in c.page.words {
                // a word in a printed box is read with its box: the box is outlined instead
                // (a word in a table cell is read alone: outlined like any word)
                if s.boxesTogether, let bx = w.box, bx >= 0, bx < c.page.boxes.count,
                   c.page.boxes[bx].cell != true { continue }
                wordRects.append(w.rect.insetBy(dx: -pad, dy: -pad))
            }
            if s.boxesTogether {
                for b in c.page.boxes where b.cell != true {
                    boxRects.append(b.rect.insetBy(dx: th * 0.1, dy: th * 0.1))
                }
            }
        }
        overlay.wordRects = wordRects
        overlay.boxRects = boxRects
        overlay.setNeedsDisplay()
    }

    private func applyFields(_ c: PageController, _ a: AppState, mode: Mode, textHeight th: CGFloat) {
        let answers = c.page.answers
        let ids = answers.map { $0.id }
        var created = false
        for ans in answers where fields[ans.id] == nil {
            let f = PageCanvasAnswerField(answerId: ans.id, delegate: self)
            fields[ans.id] = f
            fieldLayer.addSubview(f)
            created = true
        }
        let keep = Set(ids)
        for id in Array(fields.keys) where !keep.contains(id) {
            if let f = fields[id] {
                pageCanvasRemoveLater(f)
            }
            fields[id] = nil
        }
        if created || ids != fieldOrder {
            // later answers lie on top, as in the list
            for id in ids {
                if let f = fields[id] { fieldLayer.bringSubviewToFront(f) }
            }
            fieldOrder = ids
        }
        // (red and pulsing while the Hörblatt listens to the field, whatever the tool: a gap starts listening in
        // Wort and Satz too; `a.listener.isListening` is read so the fields follow the listener)
        let anyListening = a.listener.isListening
        // word outlines in answers as on the printed words (and in Sprechen, where words are spoken anew)
        let outlines = a.settings.outlines && (mode == .wort || mode == .satz || mode == .sprechen)
        let wordPad = th * 0.08
        for ans in answers {
            guard let f = fields[ans.id] else { continue }
            let active = c.activeAnswer == ans.id
            let editable = c.keyboardAnswer == ans.id
            // (one word spoken anew: only that word pulses, not the whole field)
            let respeak = active ? c.respeakRects : []
            let listening = anyListening && active && c.isListening(to: ans.id) && respeak.isEmpty
            f.update(answer: ans, room: answerRoom(ans, in: c.page), lines: c.page.answerLines(ans), textHeight: th,
                     editable: editable, active: active, listening: listening,
                     erasing: mode == .radieren, plain: c.page.blank == true)
            if anyListening && active && c.isListening(to: ans.id) {
                followListening(ans.id, text: ans.text, place: respeak)
            }
            var marks = PageCanvasAnswerMarks()
            if outlines && !editable {
                marks.outlines = answerWordRects(ans, c, textHeight: th).map { $0.insetBy(dx: -wordPad, dy: -wordPad) }
            }
            if !editable, ans.marks?.isEmpty == false {
                let paint = answerMarkPaintCached(ans, c, textHeight: th)
                marks.paintRects = paint.map { $0.rect }
                marks.paintColors = paint.map { $0.color.fill }
            }
            if !editable {
                marks.light = c.flash
                marks.strong = c.flashWord
                marks.renewed = c.renewedRects
                marks.respeak = respeak
            }
            f.setMarks(marks)
        }
        if let l = listeningField, !(anyListening && c.activeAnswer == l && c.isListening(to: l)) { listeningField = nil }
        for id in Array(answerWordCache.keys) where !keep.contains(id) {
            answerWordCache[id] = nil
        }
        for id in Array(answerPaintCache.keys) where !keep.contains(id) {
            answerPaintCache[id] = nil
        }
        focusPendingField()
    }

    private func applyDrawing(_ c: PageController) {
        let d = c.page.drawing
        if d == seenDrawing { return }
        seenDrawing = d
        // (what this view sent itself is already on the canvas)
        if d != sentDrawing { loadDrawing(d) }
    }

    private func loadDrawing(_ data: Data) {
        var drawing = PKDrawing()
        if !data.isEmpty, let d = try? PKDrawing(data: data) {
            drawing = d
        }
        loadingDrawing = true
        canvas.drawing = drawing
        loadingDrawing = false
        sentDrawing = data
    }

    /// Teal frame around the active half, only while two pages are shown side by side.
    private func updateActiveFrame() {
        var show = false
        if isActivePage, let a = app, a.twoPages, let w = window, bounds.width < w.bounds.width * 0.75 {
            show = true
        }
        let width: CGFloat = show ? 4 : 0
        if layer.borderWidth != width {
            layer.borderColor = PageCanvasPalette.teal.cgColor
            layer.borderWidth = width
        }
    }

    // MARK: - Size and zoom

    override func layoutSubviews() {
        super.layoutSubviews()
        if editingField() != nil { CrashLog.step("Tippen: Seite wird neu gelegt") }
        if scroller.frame != bounds { scroller.frame = bounds }
        if bounds.size != lastLayoutSize {
            lastLayoutSize = bounds.size
            fit(reset: needsFit)
            updateKeyboardOverlap()
            if let f = editingField() {
                revealField(f)
            } else if listeningField != nil {
                // (the answer bar came below and made the page shorter: the spoken text stays in sight)
                revealListening()
            }
        }
        updateActiveFrame()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            updateActiveFrame()
            focusPendingField()
        }
    }

    /// Smallest zoom: the whole page; start: the page width fills the view. On a new size (rotation,
    /// second page) a page shown at full width stays at full width and keeps its place.
    private func fit(reset: Bool) {
        let b = scroller.bounds.size
        guard b.width > 1, b.height > 1, pageSize.width > 1, pageSize.height > 1 else { return }
        let fitWidth = b.width / pageSize.width
        let fitAll = min(fitWidth, b.height / pageSize.height)
        let oldZoom = scroller.zoomScale
        let wasFitWidth = abs(oldZoom - fitWidthScale) <= fitWidthScale * 0.02
        let oldSize = scroller.contentSize
        let relX = oldSize.width > 0 ? max(0, scroller.contentOffset.x) / oldSize.width : 0
        let relY = oldSize.height > 0 ? max(0, scroller.contentOffset.y) / oldSize.height : 0

        scroller.minimumZoomScale = fitAll
        scroller.maximumZoomScale = max(fitWidth * 4, 1)
        fitWidthScale = fitWidth

        if reset || needsFit {
            scroller.zoomScale = fitWidth
            updateInsets()
            scroller.contentOffset = CGPoint(x: -scroller.contentInset.left, y: -scroller.contentInset.top)
            needsFit = false
            return
        }
        let zoom = wasFitWidth ? fitWidth : min(max(oldZoom, fitAll), scroller.maximumZoomScale)
        if zoom != scroller.zoomScale { scroller.zoomScale = zoom }
        updateInsets()
        let newSize = scroller.contentSize
        scroller.contentOffset = clampedOffset(CGPoint(x: relX * newSize.width, y: relY * newSize.height))
    }

    /// Centres a page smaller than the view; leaves room for the keyboard below an answer field.
    private func updateInsets() {
        let b = scroller.bounds.size
        let cs = scroller.contentSize
        let h = max(0, (b.width - cs.width) / 2)
        let v = max(0, (b.height - keyboardOverlap - cs.height) / 2)
        let insets = UIEdgeInsets(top: v, left: h, bottom: v + keyboardOverlap, right: h)
        if scroller.contentInset != insets { scroller.contentInset = insets }
    }

    private func clampedOffset(_ p: CGPoint) -> CGPoint {
        let inset = scroller.contentInset
        let cs = scroller.contentSize
        let b = scroller.bounds.size
        let minX = -inset.left
        let minY = -inset.top
        let maxX = max(minX, cs.width + inset.right - b.width)
        let maxY = max(minY, cs.height + inset.bottom - b.height)
        return CGPoint(x: min(max(p.x, minX), maxX), y: min(max(p.y, minY), maxY))
    }

    private func pageSizeOf(_ c: PageController) -> CGSize {
        let s = c.page.pixelSize
        if s.width.isFinite && s.height.isFinite && s.width >= 1 && s.height >= 1 { return s }
        let img = c.image
        return CGSize(width: max(1, img.size.width * img.scale), height: max(1, img.size.height * img.scale))
    }

    // MARK: - Scroll, canvas and text delegates

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return scrollView === scroller ? contentView : nil
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard scrollView === scroller else { return }
        if editingField() != nil { CrashLog.step("Tippen: Seite zoomt") }
        updateInsets()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // (only while typing: a loop between scrolling and the text field would show here)
        if scrollView === scroller && editingField() != nil { CrashLog.step("Tippen: Seite rollt") }
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        // (setting the text of a shown answer moves the selection too: only typing counts)
        if textView.isFirstResponder { CrashLog.step("Tippen: Cursor an \(textView.selectedRange.location)") }
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard canvasView === canvas, !loadingDrawing, let c = controller else { return }
        inkChangedInTouch = true
        let data = canvasView.drawing.dataRepresentation()
        sentDrawing = data
        c.drawingChanged(data)
    }

    func textViewDidChange(_ textView: UITextView) {
        guard let c = controller, let f = field(of: textView) else { return }
        c.setAnswerText(f.answerId, textView.text ?? "")
        f.relayout()
        // (the text grew below the edge or the keyboard: the cursor stays in sight)
        if textView.isFirstResponder { revealField(f) }
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        guard let f = field(of: textView) else { return }
        CrashLog.step("Tastatur: Bearbeiten beginnt")
        revealField(f)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        guard controller != nil, let f = field(of: textView) else { return }
        CrashLog.step("Tastatur: Bearbeiten endet")
        let id = f.answerId
        // The keyboard was closed: the field is plain again until it is tapped. Set a moment later,
        // because this can run inside a SwiftUI update, where published state must not change.
        Task { @MainActor [weak self] in
            guard let me = self, let c = me.controller, c.keyboardAnswer == id else { return }
            let typing = me.fields[id]?.textView.isFirstResponder ?? false
            if !typing { c.keyboardAnswer = nil }
        }
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        // the return key closes the keyboard (an answer is one line of thought)
        if text == "\n" {
            textView.resignFirstResponder()
            return false
        }
        return true
    }

    // MARK: - Gestures

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tapGesture {
            // every touch on this half makes it the active one
            if !isActivePage { onActivate() }
            inkChangedInTouch = false
            touchStoppedScroll = scroller.isDecelerating
        }
        // typing into the open answer field stays with the text view
        if let v = touch.view, isEditableText(v) { return false }
        // while the teacher types, a touch elsewhere only closes the keyboard (the tap) or scrolls
        if editingField() != nil && gestureRecognizer !== tapGesture
            && gestureRecognizer !== scroller.panGestureRecognizer && gestureRecognizer !== scroller.pinchGestureRecognizer {
            return false
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        let tapFirst = gestureRecognizer === tapGesture
        guard tapFirst || otherGestureRecognizer === tapGesture else { return false }
        let other = tapFirst ? otherGestureRecognizer : gestureRecognizer
        // a swipe or a scroll is no tap; the pen canvas and the eraser may see the same touch
        if other === markPan || other === lensPress || other === answerPress || other === scroller.panGestureRecognizer
            || other === scroller.pinchGestureRecognizer {
            return false
        }
        return true
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, !touchStoppedScroll, let c = controller, let a = app else { return }
        // while the teacher types: the tap only closes the keyboard (listening at the same moment froze the app)
        if c.keyboardAnswer != nil || editingField() != nil {
            c.endTyping()
            return
        }
        let mode = a.mode
        // (the pen draws a dot by itself)
        if mode == .stift { return }
        let p = g.location(in: contentView)
        if let id = answerHit(p, c) {
            c.tapAnswer(id, at: p)
            return
        }
        switch mode {
        case .wort:
            c.tapWord(at: p)
        case .satz:
            c.tapSentence(at: p)
        case .sprechen:
            c.tapSpeak(at: p)
        case .markieren:
            c.markTap(at: p)
        case .radieren:
            // a pen stroke under the finger belongs to the eraser; the tap must not also take a mark away
            if inkChangedInTouch || strokeNear(p) { return }
            c.eraseTap(at: p)
        case .stift:
            break
        }
    }

    @objc private func handleMarkPan(_ g: UIPanGestureRecognizer) {
        guard let c = controller else {
            endMarkSwipe()
            return
        }
        switch g.state {
        case .began:
            let loc = g.location(in: contentView)
            let tr = g.translation(in: contentView)
            // the swipe started where the finger came down, before the pan was recognised
            let start = CGPoint(x: loc.x - tr.x, y: loc.y - tr.y)
            let reading = c.reading
            markSwipeActive = true
            markPoints = [start]
            markStartWord = wordIndex(reading.wordAt(start, loose: true), c)
            markMulti = false
            markTouched = []
            if let s = markStartWord {
                markAdding = !c.page.marks.contains(where: { $0.word == s })
            } else {
                markAdding = true
            }
            addMarkPoint(loc, reading, c)
            showMarkPreview(c)
        case .changed:
            guard markSwipeActive else { return }
            addMarkPoint(g.location(in: contentView), c.reading, c)
            showMarkPreview(c)
        case .ended:
            guard markSwipeActive else { return }
            addMarkPoint(g.location(in: contentView), c.reading, c)
            let points = markPoints
            endMarkSwipe()
            c.markStroke(points)
        default:
            endMarkSwipe()
        }
    }

    /// The press only starts on an answer field: elsewhere the finger taps or scrolls as before.
    /// (UIView has this too: the same method serves the views' own recognizers and, as delegate, the page's.)
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === answerPress {
            guard let c = controller else { return false }
            return answerHit(gestureRecognizer.location(in: contentView), c) != nil
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    @objc private func handleAnswerPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let c = controller else { return }
        let p = g.location(in: contentView)
        guard let id = answerHit(p, c) else { return }
        c.respeakWord(id, at: p)
    }

    @objc private func handleLensPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let c = controller else { return }
        let p = g.location(in: contentView)
        endMarkSwipe()
        // (also on a word of an answer: the child's own words behave as printed ones)
        c.openLens(at: p)
    }

    /// Same reading of the swipe as `markStroke`: leaving the first word makes it a swipe across words.
    private func addMarkPoint(_ p: CGPoint, _ reading: Reading, _ c: PageController) {
        if let last = markPoints.last {
            let dx = p.x - last.x
            let dy = p.y - last.y
            if dx * dx + dy * dy < 0.25 { return }
        }
        markPoints.append(p)
        guard let h = wordIndex(reading.wordAt(p, loose: false), c) else { return }
        if !markMulti && h != markStartWord {
            markMulti = true
            if let s = markStartWord { markTouched.append(s) }
        }
        if markMulti && !markTouched.contains(h) { markTouched.append(h) }
    }

    private func showMarkPreview(_ c: PageController) {
        guard let a = app else { return }
        let reading = c.reading
        let color = a.settings.markColor
        var rects: [CGRect] = []
        if markMulti {
            // (taking marks off shows nothing until the finger lifts)
            if markAdding {
                for i in markTouched {
                    let m = Mark(id: previewMarkId, word: i, color: color, from: nil, to: nil)
                    if let r = reading.markRect(m) { rects.append(r) }
                }
            }
        } else if let i = markStartWord, i >= 0, i < c.page.words.count {
            // a swipe within one word marks the whole word (as in `markStroke`)
            let w = c.page.words[i].rect
            let xs = markPoints.map { min(max($0.x, w.minX), w.maxX) }
            if let lo = xs.min(), let hi = xs.max(), hi - lo >= w.height * 0.3 {
                let m = Mark(id: previewMarkId, word: i, color: color, from: nil, to: nil)
                if let r = reading.markRect(m) { rects.append(r) }
            }
        }
        let path = UIBezierPath()
        let radius = textHeight * 0.15
        for r in rects {
            if let piece = PageCanvasOverlayView.roundedPath(r, radius) { path.append(piece) }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.fillColor = color.fill.cgColor
        previewLayer.path = rects.isEmpty ? nil : path.cgPath
        CATransaction.commit()
    }

    private func endMarkSwipe() {
        markSwipeActive = false
        markPoints = []
        markTouched = []
        markMulti = false
        markStartWord = nil
        if previewLayer.path != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.path = nil
            CATransaction.commit()
        }
    }

    // MARK: - Hits

    /// The answer field under the finger (topmost), as it is shown.
    /// Where the marker colour of an answer lies; kept until the answer changes.
    private func answerMarkPaintCached(_ a: Answer, _ c: PageController,
                                       textHeight th: CGFloat) -> [(rect: CGRect, color: MarkColor)] {
        let key = "\(a.text)|\(a.rect)|\(a.gap?.uuidString ?? "-")|\(th)|\(AnswerStyle.wordSpacing)|\(a.marks ?? [])"
        if let cached = answerPaintCache[a.id], cached.key == key { return cached.paint }
        let paint = answerMarkPaint(a, in: c.page, textHeight: th)
        answerPaintCache[a.id] = (key: key, paint: paint)
        return paint
    }

    /// Where the words of an answer stand (laid out as the field shows them); kept until the answer changes.
    private func answerWordRects(_ a: Answer, _ c: PageController, textHeight th: CGFloat) -> [CGRect] {
        let key = "\(a.text)|\(a.rect)|\(a.gap?.uuidString ?? "-")|\(th)|\(c.page.answerLines(a)?.count ?? 0)|"
            + "\(AnswerStyle.wordSpacing)"
        if let cached = answerWordCache[a.id], cached.key == key { return cached.rects }
        let rects = c.answerWordList(a).map { $0.rect }
        answerWordCache[a.id] = (key: key, rects: rects)
        return rects
    }

    private func answerHit(_ p: CGPoint, _ c: PageController) -> UUID? {
        let pad = textHeight * 0.2
        for a in c.page.answers.reversed() {
            if let lines = c.page.answerLines(a) {
                // an answer on writing lines: its bands only (the printed text before the first line stays free)
                let bands = answerFieldBands(a.text, lines: lines, textHeight: textHeight)
                if bands.contains(where: { $0.insetBy(dx: -pad, dy: -pad).contains(p) }) { return a.id }
                continue
            }
            let r = fields[a.id]?.frame ?? a.rect
            if r.insetBy(dx: -pad, dy: -pad).contains(p) { return a.id }
        }
        return nil
    }

    private func strokeNear(_ p: CGPoint) -> Bool {
        let tol = max(textHeight * 0.5, 12)
        for stroke in canvas.drawing.strokes {
            if !stroke.renderBounds.insetBy(dx: -tol, dy: -tol).contains(p) { continue }
            let t = stroke.transform
            for sp in stroke.path {
                let q = sp.location.applying(t)
                let dx = q.x - p.x
                let dy = q.y - p.y
                if dx * dx + dy * dy <= tol * tol { return true }
            }
        }
        return false
    }

    /// Word id → index in `page.words` (kept equal; checked anyway).
    private func wordIndex(_ id: Int?, _ c: PageController) -> Int? {
        guard let id = id else { return nil }
        let words = c.page.words
        if id >= 0 && id < words.count && words[id].id == id { return id }
        return words.firstIndex(where: { $0.id == id })
    }

    private func isEditableText(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let v = current, v !== self {
            if let tv = v as? UITextView, tv.isEditable { return true }
            current = v.superview
        }
        return false
    }

    private func field(of textView: UITextView) -> PageCanvasAnswerField? {
        for f in fields.values where f.textView === textView { return f }
        return nil
    }

    private func editingField() -> PageCanvasAnswerField? {
        for f in fields.values where f.textView.isFirstResponder { return f }
        return nil
    }

    // MARK: - Keyboard

    /// Opens the keyboard for a field that asked for it, once the view is on screen – a moment later, outside the
    /// update or layout pass that asked for it (UIKit must not hand out the keyboard in the middle of one).
    private func focusPendingField() {
        guard window != nil, !focusScheduled, fields.values.contains(where: { $0.focusPending }) else { return }
        focusScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let me = self else { return }
            me.focusScheduled = false
            me.focusPendingNow()
        }
    }

    private func focusPendingNow() {
        guard window != nil else { return }
        for f in fields.values where f.focusPending {
            if f.textView.isFirstResponder {
                f.focusPending = false
                continue
            }
            guard f.editable, f.superview != nil, f.window != nil else { continue }
            if !CrashLog.tracing { CrashLog.begin("Tastatur wird geöffnet") }
            let tv = f.textView
            CrashLog.step("Tastatur: Feld wird aktiv (bearbeitbar \(tv.isEditable), versteckt \(tv.isHidden), "
                          + "Größe \(Int(tv.bounds.width))×\(Int(tv.bounds.height)), Hauptfenster \(window?.isKeyWindow ?? false))")
            // (the keyboard comes only to the key window)
            if let w = window, !w.isKeyWindow { w.makeKey() }
            let ok = tv.becomeFirstResponder()
            CrashLog.step(ok ? "Tastatur: Feld ist aktiv" : "Tastatur: Feld nimmt die Tastatur nicht")
            guard ok else { continue }
            tv.reloadInputViews()
            let fid = f.answerId
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let me = self, let field = me.fields[fid] else { return }
                let t = field.textView
                var kb = "nein"
                if let k = me.keyboardScreenFrame { kb = String(Int(k.height)) + " hoch" }
                let key = me.window?.isKeyWindow ?? false
                CrashLog.step("Nach 1 s: Feld aktiv \(t.isFirstResponder), bearbeitbar \(t.isEditable), "
                              + "Tastatur gemeldet " + kb + ", Hauptfenster \(key), Fenster \(t.window != nil)")
            }
            f.focusPending = false
            // the teacher types instead of the child: the word to replace is selected, or the cursor is at its place
            if let c = controller, c.keyboardAnswer == f.answerId, let sel = c.keyboardSelection {
                c.keyboardSelection = nil
                let id = f.answerId
                DispatchQueue.main.async { [weak self] in
                    guard let me = self, let field = me.fields[id], field.textView.isFirstResponder else { return }
                    let length = ((field.textView.text ?? "") as NSString).length
                    if sel.location >= 0 && sel.location + sel.length <= length {
                        CrashLog.step("Tastatur: Wort markieren")
                        field.textView.selectedRange = sel
                        CrashLog.step("Tastatur: Wort markiert")
                    }
                }
            }
            CrashLog.step("Tastatur: Feld wird sichtbar geschoben")
            revealField(f)
            // (the keyboard slides in meanwhile; only then the steps count as done)
            // (the trace goes on while the own keyboard is open: OwnKeyboard ends it)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if CrashLog.tracing && !OwnKeyboard.shared.visible { CrashLog.done("Tastatur offen") }
            }
        }
    }

    @objc private func keyboardWillChange(_ note: Notification) {
        guard let value = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
        keyboardScreenFrame = value.cgRectValue
        CrashLog.step("Tastatur erscheint")
        updateKeyboardOverlap()
        if let f = editingField() { revealField(f) }
    }

    @objc private func keyboardWillHide(_ note: Notification) {
        CrashLog.step("Tastatur geht weg")
        keyboardScreenFrame = nil
        updateKeyboardOverlap()
    }

    /// How far the keyboard covers this view, only while one of its answer fields is typed into.
    private func updateKeyboardOverlap() {
        var overlap: CGFloat = 0
        if let own = OwnKeyboard.shared.frameInWindow, let w = window, editingField() != nil {
            // the own keyboard, in the coordinates of the main window
            let hit = bounds.intersection(convert(own, from: w))
            if !hit.isNull { overlap = hit.height }
        } else if let kb = keyboardScreenFrame, let w = window, editingField() != nil {
            let space: UICoordinateSpace
            if let screen = w.windowScene?.screen {
                space = screen.coordinateSpace
            } else {
                space = w
            }
            let local = convert(kb, from: space)
            let hit = bounds.intersection(local)
            if !hit.isNull { overlap = hit.height }
        }
        if overlap != keyboardOverlap {
            keyboardOverlap = overlap
            updateInsets()
        }
    }

    /// The Hörblatt starts listening into a field, or the spoken text grew: the place of the text is shown (a moment
    /// later, outside the update that showed it).
    private func followListening(_ id: UUID, text: String, place: [CGRect]) {
        if listeningField == id && listeningText == text && listeningPlace == place { return }
        listeningField = id
        listeningText = text
        listeningPlace = place
        DispatchQueue.main.async { [weak self] in
            guard let me = self, me.listeningField == id else { return }
            me.revealListening()
        }
    }

    /// Shows the place the Hörblatt listens for: the marked word(s) or the place between words, else the field.
    private func revealListening() {
        guard let id = listeningField, let f = fields[id] else { return }
        guard let first = listeningPlace.first else {
            revealField(f)
            return
        }
        // (the last one: words are added at the end of the new ones)
        let last = listeningPlace.last ?? first
        let r = contentView.convert(last, to: scroller)
        revealRect(r.insetBy(dx: 0, dy: -r.height * 0.5))
    }

    /// Scrolls so the field is visible above the keyboard (and above the answer bar). A field higher than the view
    /// (the writing of a Schreibblatt) shows the place where the text goes on: the cursor, else the end of the text.
    private func revealField(_ f: PageCanvasAnswerField) {
        guard f.superview != nil else { return }
        var r = f.convert(f.bounds, to: scroller)
        let visible = max(40, scroller.bounds.height - keyboardOverlap)
        if r.height > visible * 0.7 {
            let tv = f.textView
            let place = tv.isFirstResponder ? (tv.selectedTextRange?.end ?? tv.endOfDocument) : tv.endOfDocument
            let caret = tv.caretRect(for: place)
            if caret.height > 0 && caret.origin.x.isFinite && caret.origin.y.isFinite {
                let c = tv.convert(caret, to: scroller)
                // a line above and below the place (in screen points of the zoomed page)
                r = CGRect(x: r.minX, y: c.minY - c.height, width: r.width, height: c.height * 3)
                    .intersection(r)
                if r.isNull || r.isEmpty { return }
                if r.width > scroller.bounds.width { r.size.width = scroller.bounds.width }
            }
        }
        revealRect(r)
    }

    /// Scrolls as little as needed so `r` (coordinates of the scroll view) is visible above the keyboard.
    private func revealRect(_ r: CGRect) {
        let b = scroller.bounds.size
        let visibleHeight = max(40, b.height - keyboardOverlap)
        let margin: CGFloat = 24
        var off = scroller.contentOffset
        if r.maxY + margin > off.y + visibleHeight { off.y = r.maxY + margin - visibleHeight }
        if r.minY - margin < off.y { off.y = r.minY - margin }
        if r.maxX + margin > off.x + b.width { off.x = r.maxX + margin - b.width }
        if r.minX - margin < off.x { off.x = r.minX - margin }
        off = clampedOffset(off)
        if off != scroller.contentOffset { scroller.setContentOffset(off, animated: true) }
    }
}

// MARK: - Helpers

// Giving up the keyboard (or changing the text of the field that has it) asks SwiftUI for the responder chain. Done in
// the middle of a SwiftUI update (updateUIView → applyState → field update), SwiftUI waits on itself and the Hörblatt
// hangs for good (iPad, Version 100: stuck in AttributeGraph under `responderNode`). So it happens a moment later.

/// The text view gives up the keyboard after the current update.
@MainActor fileprivate func pageCanvasResignLater(_ tv: UITextView) {
    CrashLog.step("Feld gibt die Tastatur gleich ab")
    DispatchQueue.main.async {
        guard tv.isFirstResponder else { return }
        tv.resignFirstResponder()
        CrashLog.step("Feld hat die Tastatur abgegeben")
    }
}

/// A field that goes away: at once, or – while it is typed into – right after the update.
/// (Taking a typed-into field out of the window gives up the keyboard as well – the same hang.)
@MainActor fileprivate func pageCanvasRemoveLater(_ f: PageCanvasAnswerField) {
    guard f.textView.isFirstResponder else {
        f.removeFromSuperview()
        return
    }
    CrashLog.step("Feld geht weg, Tastatur gleich frei")
    DispatchQueue.main.async {
        if f.textView.isFirstResponder { f.textView.resignFirstResponder() }
        f.removeFromSuperview()
    }
}

/// Typical text height of the page (same fallback as `Reading`).
fileprivate func pageCanvasTextHeight(_ page: Page) -> CGFloat {
    let th = page.textHeight
    if th.isFinite && th > 1 { return th }
    return max(12, page.pixelSize.height * 0.024)
}

fileprivate enum PageCanvasPalette {
    static var purple: UIColor { return UIColor(red: 124 / 255, green: 58 / 255, blue: 237 / 255, alpha: 1) }
    static var orange: UIColor { return UIColor(red: 234 / 255, green: 88 / 255, blue: 12 / 255, alpha: 1) }
    static var teal: UIColor { return UIColor(red: 15 / 255, green: 118 / 255, blue: 110 / 255, alpha: 1) }
    static var slate: UIColor { return UIColor(red: 71 / 255, green: 85 / 255, blue: 105 / 255, alpha: 1) }
    static var answerInk: UIColor { return UIColor(red: 0.11, green: 0.25, blue: 0.69, alpha: 1) }
    static var answerBackground: UIColor { return UIColor(red: 237 / 255, green: 233 / 255, blue: 254 / 255, alpha: 0.92) }
    static var answerListening: UIColor { return UIColor(red: 221 / 255, green: 214 / 255, blue: 254 / 255, alpha: 0.97) }
}

/// What the overlay shows; a change in any of it redraws.
fileprivate struct PageCanvasOverlayKey: Equatable {
    var words: [Word]
    var boxes: [PrintedBox]
    var gaps: [Gap]
    var marks: [Mark]
    var flash: [CGRect]
    var flashWord: [CGRect]
    var hints: Bool
    var boxesTogether: Bool
    var markGaps: Bool
    var textHeight: CGFloat
}

fileprivate struct PageCanvasToolKey: Equatable {
    var mode: Mode
    var pen: PenColor
    var width: CGFloat
}

fileprivate struct PageCanvasMarkPaint {
    var rect: CGRect
    var color: UIColor
}

/// Lets touches through where no answer field is, so the pen canvas and the page below get them.
fileprivate final class PageCanvasPassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

// MARK: - Overlay

/// Marks, gaps, word outlines and the read-aloud light, drawn in page pixels.
fileprivate final class PageCanvasOverlayView: UIView {
    var textHeight: CGFloat = 20
    var marks: [PageCanvasMarkPaint] = []
    var gapRects: [CGRect] = []
    var wordRects: [CGRect] = []
    var boxRects: [CGRect] = []
    var flash: [CGRect] = []
    /// the word being spoken: strong orange
    var flashWord: [CGRect] = []
    /// A page is thousands of points wide: at screen scale its backing store would take several times
    /// the memory, and on screen it is shown smaller anyway.
    private var drawScale: CGFloat = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        clearsContextBeforeDrawing = true
        contentScaleFactor = drawScale
    }

    required init?(coder: NSCoder) {
        return nil
    }

    /// At most about 8 million backing pixels, never more than 1 pixel per point.
    func limitScale(for size: CGSize) {
        let area = max(1, size.width * size.height)
        drawScale = max(0.5, min(1, (8_000_000 / area).squareRoot()))
        if contentScaleFactor != drawScale { contentScaleFactor = drawScale }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // (UIKit may set the screen's scale when the view joins a window)
        if contentScaleFactor != drawScale { contentScaleFactor = drawScale }
    }

    static func roundedPath(_ r: CGRect, _ radius: CGFloat) -> UIBezierPath? {
        guard r.minX.isFinite, r.minY.isFinite, r.width.isFinite, r.height.isFinite,
              r.width > 0.5, r.height > 0.5 else { return nil }
        let rad = max(0, min(radius, r.width / 2, r.height / 2))
        return UIBezierPath(roundedRect: r, cornerRadius: rad)
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let th = max(textHeight, 4)
        let radius = th * 0.15

        // marks first, like a highlighter on the paper
        for m in marks where m.rect.intersects(rect) {
            guard let p = PageCanvasOverlayView.roundedPath(m.rect, radius) else { continue }
            fill(ctx, p, m.color)
        }

        let purple = PageCanvasPalette.purple
        let gapFill = purple.withAlphaComponent(0.12)
        let gapLine = max(2.5, th * 0.08)
        let gapDash: [CGFloat] = [th * 0.25, th * 0.18]
        for g in gapRects where g.insetBy(dx: -gapLine, dy: -gapLine).intersects(rect) {
            guard let p = PageCanvasOverlayView.roundedPath(g, radius) else { continue }
            fill(ctx, p, gapFill)
            stroke(ctx, p, purple, width: gapLine, dash: gapDash)
        }

        let orange = PageCanvasPalette.orange
        if !boxRects.isEmpty {
            let boxColor = orange.withAlphaComponent(0.7)
            let boxLine = max(2, th * 0.07)
            let boxDash: [CGFloat] = [th * 0.25, th * 0.18]
            for b in boxRects where b.insetBy(dx: -boxLine, dy: -boxLine).intersects(rect) {
                guard let p = PageCanvasOverlayView.roundedPath(b, radius) else { continue }
                stroke(ctx, p, boxColor, width: boxLine, dash: boxDash)
            }
        }
        if !wordRects.isEmpty {
            let wordColor = orange.withAlphaComponent(0.5)
            let wordLine = max(1.5, th * 0.045)
            let wordDash: [CGFloat] = [th * 0.15, th * 0.15]
            for w in wordRects where w.insetBy(dx: -wordLine, dy: -wordLine).intersects(rect) {
                guard let p = PageCanvasOverlayView.roundedPath(w, radius) else { continue }
                stroke(ctx, p, wordColor, width: wordLine, dash: wordDash)
            }
        }

        // the light while reading: lighter for a sentence over several lines
        if !flash.isEmpty {
            let flashFill = orange.withAlphaComponent(flash.count > 1 ? 0.10 : 0.18)
            let flashLine = max(3, th * 0.1)
            for f in flash where f.insetBy(dx: -flashLine, dy: -flashLine).intersects(rect) {
                guard let p = PageCanvasOverlayView.roundedPath(f, radius) else { continue }
                fill(ctx, p, flashFill)
                stroke(ctx, p, orange, width: flashLine, dash: [])
            }
        }
        // the word being spoken: strong, so the child can read along
        for f in flashWord where f.intersects(rect) {
            guard let p = PageCanvasOverlayView.roundedPath(f, radius) else { continue }
            fill(ctx, p, orange.withAlphaComponent(0.45))
        }
    }

    private func fill(_ ctx: CGContext, _ path: UIBezierPath, _ color: UIColor) {
        ctx.saveGState()
        ctx.addPath(path.cgPath)
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private func stroke(_ ctx: CGContext, _ path: UIBezierPath, _ color: UIColor, width: CGFloat, dash: [CGFloat]) {
        ctx.saveGState()
        ctx.addPath(path.cgPath)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(width)
        ctx.setLineJoin(.round)
        if !dash.isEmpty { ctx.setLineDash(phase: 0, lengths: dash) }
        ctx.strokePath()
        ctx.restoreGState()
    }
}

// MARK: - Answer field

/// What lights up in an answer field (page pixels): word outlines, the light while reading (the whole answer, the word
/// being spoken), the word just spoken anew (green), the word being spoken anew (red, pulsing).
fileprivate struct PageCanvasAnswerMarks: Equatable {
    var outlines: [CGRect] = []
    var light: [CGRect] = []
    var strong: [CGRect] = []
    var renewed: [CGRect] = []
    var respeak: [CGRect] = []
    /// Marker colour on words and letters of the answer.
    var paintRects: [CGRect] = []
    var paintColors: [UIColor] = []
}

fileprivate final class PageCanvasAnswerMarksView: UIView {
    var marks = PageCanvasAnswerMarks()
    /// The field's place on the page (marks come in page pixels).
    var offset = CGPoint.zero
    var th: CGFloat = 20
    private let pulse = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
        let still = NSNull()
        pulse.actions = ["path": still, "bounds": still, "position": still, "hidden": still]
        pulse.fillColor = UIColor(red: 220 / 255, green: 38 / 255, blue: 38 / 255, alpha: 0.35).cgColor
        pulse.strokeColor = UIColor(red: 220 / 255, green: 38 / 255, blue: 38 / 255, alpha: 1).cgColor
        pulse.isHidden = true
        layer.addSublayer(pulse)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    private func local(_ r: CGRect) -> CGRect {
        return r.offsetBy(dx: -offset.x, dy: -offset.y)
    }

    /// The word(s) being spoken anew pulse red.
    func updatePulse() {
        if marks.respeak.isEmpty {
            if !pulse.isHidden {
                pulse.removeAnimation(forKey: "hoerblattRespeak")
                pulse.isHidden = true
            }
            return
        }
        let path = UIBezierPath()
        for r in marks.respeak {
            let box = local(r).insetBy(dx: -th * 0.12, dy: -th * 0.12)
            path.append(UIBezierPath(roundedRect: box, cornerRadius: th * 0.2))
        }
        pulse.frame = bounds
        pulse.path = path.cgPath
        pulse.lineWidth = max(2, th * 0.08)
        if pulse.isHidden {
            pulse.isHidden = false
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 0.35
            anim.toValue = 1
            anim.duration = 0.5
            anim.autoreverses = true
            anim.repeatCount = Float.infinity
            pulse.add(anim, forKey: "hoerblattRespeak")
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let orange = PageCanvasPalette.orange
        let radius = th * 0.2
        func path(_ r: CGRect) -> UIBezierPath {
            return UIBezierPath(roundedRect: local(r), cornerRadius: radius)
        }
        // marker colour first, as on paper (under everything else)
        if !marks.paintRects.isEmpty {
            ctx.saveGState()
            ctx.setBlendMode(.multiply)
            for (k, r) in marks.paintRects.enumerated() where k < marks.paintColors.count {
                ctx.addPath(UIBezierPath(roundedRect: local(r).insetBy(dx: -th * 0.04, dy: -th * 0.04),
                                         cornerRadius: th * 0.12).cgPath)
                ctx.setFillColor(marks.paintColors[k].cgColor)
                ctx.fillPath()
            }
            ctx.restoreGState()
        }
        // word outlines: where one word ends and the next begins
        if !marks.outlines.isEmpty {
            ctx.saveGState()
            ctx.setStrokeColor(orange.withAlphaComponent(0.6).cgColor)
            ctx.setLineWidth(max(1.5, th * 0.045))
            ctx.setLineDash(phase: 0, lengths: [th * 0.15, th * 0.15])
            for r in marks.outlines {
                ctx.addPath(path(r).cgPath)
            }
            ctx.strokePath()
            ctx.restoreGState()
        }
        for r in marks.light {
            ctx.saveGState()
            ctx.addPath(path(r).cgPath)
            ctx.setFillColor(orange.withAlphaComponent(0.2).cgColor)
            ctx.fillPath()
            ctx.addPath(path(r).cgPath)
            ctx.setStrokeColor(orange.cgColor)
            ctx.setLineWidth(max(2, th * 0.07))
            ctx.strokePath()
            ctx.restoreGState()
        }
        for r in marks.strong {
            ctx.saveGState()
            ctx.addPath(path(r).cgPath)
            ctx.setFillColor(orange.withAlphaComponent(0.55).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }
        for r in marks.renewed {
            ctx.saveGState()
            ctx.addPath(path(r.insetBy(dx: -th * 0.12, dy: -th * 0.12)).cgPath)
            ctx.setFillColor(UIColor(red: 22 / 255, green: 163 / 255, blue: 74 / 255, alpha: 0.45).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }
    }
}

/// The rows of an answer written onto writing lines (each row where its line is).
fileprivate final class PageCanvasAnswerRows: UIView {
    var rows: [(text: String, origin: CGPoint)] = []
    var font = UIFont.systemFont(ofSize: 12)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func draw(_ rect: CGRect) {
        for row in rows {
            answerAttributed(row.text, font: font, color: PageCanvasPalette.answerInk).draw(at: row.origin)
        }
    }
}

/// One answer on the page: blue text on light purple, growing downwards with its text.
/// Only the field that should get the keyboard takes touches; all others are hit-tested by the page.
fileprivate final class PageCanvasAnswerField: UIView {
    let answerId: UUID
    let textView = UITextView(frame: .zero, textContainer: nil)
    /// Wants the keyboard as soon as the view can take it.
    var focusPending = false
    private(set) var editable = false
    private var answerRect = CGRect.zero
    private var th: CGFloat = 20
    private var fontSize: CGFloat = 0
    private var pulsing = false
    /// What the text view shows (text, size, word spacing), so it is set again only when one of them changes.
    private var shownKey: String? = nil
    /// Still holding the keyboard although typing is over: it is given up a moment later (`releaseKeyboard`).
    private var releasing = false
    /// What the last update wanted (used once the keyboard is given up).
    private var wantEditable = false
    private var wantText = ""
    /// The writing of an empty sheet: no field drawn, the text from the top.
    private var plain = false
    /// An answer over several writing lines: its lines (written onto them, the field shaped like them).
    private var lines: [CGRect]? = nil
    /// The field shaped like the lines (instead of the view's own background and border).
    private let shape = CAShapeLayer()
    /// The rows of text on the lines (instead of the text view, except while typing).
    private let rowsView = PageCanvasAnswerRows(frame: .zero)
    /// Word outlines and the light while reading, drawn INSIDE the field (under the writing): on the page they would
    /// lie behind the field and could not be seen.
    private let marksView = PageCanvasAnswerMarksView(frame: .zero)

    init(answerId: UUID, delegate: UITextViewDelegate) {
        self.answerId = answerId
        super.init(frame: .zero)
        clipsToBounds = false
        isUserInteractionEnabled = false
        backgroundColor = PageCanvasPalette.answerBackground
        layer.borderColor = PageCanvasPalette.purple.cgColor
        layer.shadowColor = PageCanvasPalette.purple.cgColor
        layer.shadowOffset = CGSize.zero
        layer.shadowOpacity = 0

        textView.backgroundColor = .clear
        textView.textColor = PageCanvasPalette.answerInk
        textView.tintColor = PageCanvasPalette.purple
        textView.isScrollEnabled = false
        textView.scrollsToTop = false
        textView.textContainerInset = UIEdgeInsets.zero
        textView.textContainer.lineFragmentPadding = 0
        textView.autocapitalizationType = .sentences
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.returnKeyType = .done
        textView.isEditable = false
        textView.isSelectable = false
        textView.accessibilityLabel = "Antwort"
        textView.delegate = delegate
        shape.isHidden = true
        shape.lineJoin = .round
        // (no implicit animations: the field follows the text at once)
        let still = NSNull()
        shape.actions = ["path": still, "bounds": still, "position": still, "fillColor": still, "strokeColor": still,
                         "lineWidth": still, "hidden": still]
        layer.insertSublayer(shape, at: 0)
        // (in this order: background shape, marks, writing)
        addSubview(marksView)
        rowsView.isHidden = true
        addSubview(rowsView)
        addSubview(textView)
    }

    /// The marks in page pixels; drawn where they fall into the field.
    func setMarks(_ marks: PageCanvasAnswerMarks) {
        marksView.frame = bounds
        marksView.th = th
        marksView.offset = frame.origin
        // (a field on writing lines: only inside its shape – the printed text before the first line stays free)
        if lines != nil, let p = shape.path {
            let mask = (marksView.layer.mask as? CAShapeLayer) ?? CAShapeLayer()
            mask.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
            mask.frame = marksView.bounds
            mask.path = p
            marksView.layer.mask = mask
        } else if marksView.layer.mask != nil {
            marksView.layer.mask = nil
        }
        if marksView.marks != marks {
            marksView.marks = marks
            marksView.setNeedsDisplay()
        }
        marksView.updatePulse()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    static func answerFont(_ size: CGFloat) -> UIFont {
        return answerUIFont(size)
    }

    func update(answer: Answer, room: CGFloat?, lines newLines: [CGRect]?, textHeight: CGFloat, editable newEditable: Bool,
                active: Bool, listening: Bool, erasing: Bool, plain newPlain: Bool = false) {
        th = max(4, textHeight)
        plain = newPlain
        answerRect = answer.rect
        lines = newLines
        // (see below: the field that still has the keyboard is not changed now)
        if newLines == nil && !(!newEditable && textView.isFirstResponder) {
            // smaller in a table cell, so a long spoken answer still fits (down to half the size)
            setFontSize(answerFontSize(answer.text, width: answer.rect.width, limit: room, textHeight: th,
                                       font: PageCanvasAnswerField.answerFont))
        }
        wantEditable = newEditable
        wantText = answer.text
        // Typing is over but the field still has the keyboard: nothing on the text view changes now. In the middle of
        // a SwiftUI update, changing its text or giving up the keyboard makes SwiftUI wait on itself – the Hörblatt
        // hung for good (iPad, Version 100). A moment later, outside the update, it is safe.
        let holding = !newEditable && textView.isFirstResponder
        if holding {
            if !releasing {
                releasing = true
                CrashLog.step("Feld gibt die Tastatur gleich ab")
                DispatchQueue.main.async { [weak self] in self?.releaseKeyboard() }
            }
        } else if newEditable {
            // (not while the keyboard composes a word, and the cursor stays where it is when nothing changed)
            if textView.text != answer.text && textView.markedTextRange == nil {
                textView.text = answer.text
            }
            shownKey = nil
        } else {
            // shown, not typed: the spaces widened as the teacher set them (`AnswerStyle.wordSpacing`)
            let key = "\(answer.text)|\(fontSize)|\(AnswerStyle.wordSpacing)"
            if key != shownKey {
                textView.attributedText = answerAttributed(answer.text, font: PageCanvasAnswerField.answerFont(max(1, fontSize)),
                                                           color: PageCanvasPalette.answerInk)
                shownKey = key
            }
        }
        if newEditable != editable && !holding {
            setEditable(newEditable)
        }

        let line = max(2, th * 0.06)
        let fill = listening ? PageCanvasPalette.answerListening : PageCanvasPalette.answerBackground
        let stroke = erasing ? PageCanvasPalette.slate : PageCanvasPalette.purple
        layer.cornerRadius = th * 0.3
        if lines == nil && newPlain {
            // the writing of an empty sheet: no field drawn, only while listening a light colour
            layer.borderWidth = 0
            backgroundColor = listening ? fill : .clear
        } else if lines == nil {
            layer.borderWidth = active ? line * 2 : line
            layer.borderColor = stroke.cgColor
            backgroundColor = fill
        } else {
            // (the shape draws background and border)
            layer.borderWidth = 0
            backgroundColor = .clear
            shape.fillColor = fill.cgColor
            shape.strokeColor = stroke.cgColor
            shape.lineWidth = active ? line * 2 : line
        }
        layer.shadowRadius = th * 0.35
        layer.shadowOpacity = active ? 0.45 : 0
        setPulsing(listening)
        relayout()
    }

    private func setFontSize(_ size: CGFloat) {
        if size != fontSize {
            fontSize = size
            textView.font = PageCanvasAnswerField.answerFont(size)
        }
    }

    private func setEditable(_ on: Bool) {
        editable = on
        textView.isEditable = on
        textView.isSelectable = on
        isUserInteractionEnabled = on
        focusPending = on
        CrashLog.step(on ? "Feld: zum Tippen bereit" : "Feld: Tippen aus")
    }

    /// Outside the SwiftUI update: the keyboard goes, then the field shows the answer as when not typed.
    private func releaseKeyboard() {
        releasing = false
        if wantEditable { return }
        if textView.isFirstResponder { textView.resignFirstResponder() }
        CrashLog.step("Feld hat die Tastatur abgegeben")
        if editable { setEditable(false) }
        let key = "\(wantText)|\(fontSize)|\(AnswerStyle.wordSpacing)"
        if key != shownKey {
            textView.attributedText = answerAttributed(wantText, font: PageCanvasAnswerField.answerFont(max(1, fontSize)),
                                                       color: PageCanvasPalette.answerInk)
            shownKey = key
        }
        relayout()
    }

    /// Width as stored (at least two letters), height as the text needs, never smaller than stored.
    /// An answer over several writing lines: written onto the lines instead.
    func relayout() {
        if let lines = lines {
            relayoutOnLines(lines)
            return
        }
        if editable { CrashLog.step("Tippen: Feld wird neu gelegt") }
        shape.isHidden = true
        rowsView.isHidden = true
        textView.isHidden = false
        textView.textContainer.exclusionPaths = []
        let padX = th * 0.15
        let padY = th * 0.06
        let width = max(answerRect.width, th * 2)
        let innerWidth = max(1, width - 2 * padX)
        let fitted = textView.sizeThatFits(CGSize(width: innerWidth, height: CGFloat.greatestFiniteMagnitude))
        let textHeight = max(fitted.height, fontSize * 1.25)
        let height = max(answerRect.height, th * 1.5, textHeight + 2 * padY)
        let newFrame = CGRect(x: answerRect.minX, y: answerRect.minY, width: width, height: height)
        if frame != newFrame { frame = newFrame }
        let textFrame = CGRect(x: padX, y: plain ? padY : max(padY, (height - textHeight) / 2), width: innerWidth,
                               height: textHeight)
        if textView.frame != textFrame { textView.frame = textFrame }
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: min(layer.cornerRadius, height / 2)).cgPath
    }

    /// One field shaped like the writing lines, each row of the answer on its line (as in the finished picture).
    /// While typing, the text view lies over the field, kept off the printed text before the first line.
    private func relayoutOnLines(_ lines: [CGRect]) {
        let layout = answerLineLayout(textView.text ?? "", lines: lines, textHeight: th, font: PageCanvasAnswerField.answerFont)
        setFontSize(layout.fontSize)
        var box = layout.frame
        if box.isNull || box.isEmpty { box = CGRect(x: answerRect.minX, y: answerRect.minY, width: max(1, answerRect.width), height: max(1, answerRect.height)) }
        let padX = th * 0.15
        let padY = th * 0.06
        if editable {
            CrashLog.step("Tastatur: Antwort auf Linien – Textfeld legen")
            let inner = CGRect(x: box.minX + padX, y: box.minY + padY, width: max(1, box.width - 2 * padX),
                               height: max(1, box.height - 2 * padY))
            var free: [UIBezierPath] = []
            for band in layout.bands {
                let left = CGRect(x: inner.minX, y: band.minY, width: band.minX + padX - inner.minX, height: band.height)
                let right = CGRect(x: band.maxX - padX, y: band.minY, width: inner.maxX - band.maxX + padX, height: band.height)
                for r in [left, right] where r.width > 1 {
                    free.append(UIBezierPath(rect: r.offsetBy(dx: -inner.minX, dy: -inner.minY)))
                }
            }
            textView.textContainer.exclusionPaths = free
            let fitted = textView.sizeThatFits(CGSize(width: inner.width, height: CGFloat.greatestFiniteMagnitude))
            let textHeight = max(inner.height, fitted.height)
            box.size.height = max(box.height, textHeight + 2 * padY)
            let textFrame = CGRect(x: padX, y: padY, width: inner.width, height: textHeight)
            if textView.frame != textFrame { textView.frame = textFrame }
        } else {
            textView.textContainer.exclusionPaths = []
        }
        if frame != box { frame = box }
        let move = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        let path = answerBandsPath(layout.bands)
        path.apply(move)
        shape.frame = bounds
        shape.path = path.cgPath
        shape.isHidden = false
        layer.shadowPath = path.cgPath
        textView.isHidden = !editable
        rowsView.isHidden = editable
        rowsView.frame = bounds
        let font = PageCanvasAnswerField.answerFont(layout.fontSize)
        rowsView.font = font
        rowsView.rows = layout.rows.map { row in
            (text: row.text, origin: row.origin.applying(move))
        }
        rowsView.setNeedsDisplay()
    }

    /// The glow pulses while the app listens for this field.
    private func setPulsing(_ on: Bool) {
        if on == pulsing { return }
        pulsing = on
        if on {
            let anim = CABasicAnimation(keyPath: "shadowOpacity")
            anim.fromValue = 0.2
            anim.toValue = 0.95
            anim.duration = 0.55
            anim.autoreverses = true
            anim.repeatCount = Float.infinity
            anim.isRemovedOnCompletion = false
            layer.add(anim, forKey: "hoerblattListen")
        } else {
            layer.removeAnimation(forKey: "hoerblattListen")
        }
    }
}
