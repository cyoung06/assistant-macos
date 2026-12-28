import AppKit

/**
 * Typed text boxes on notebook pages (the core's NotebookText): set as every app sets them, in
 * Pretendard at the box's size, wrapped to its width, each line 1.35 times the size apart with the
 * baseline 1.0 times the size below the line's top (the core's TEXT_LINE and TEXT_ASCENT, as the
 * server's PDF has them); a box is as tall as its lines.
 */
enum TextBoxes {
    static let line: CGFloat = 1.35
    static let ascent: CGFloat = 1.0
    static let sizes: ClosedRange<Float> = 8...48

    /** How a box's text is set at [size] (points, on the page or scaled to the screen) in [color]. */
    static func attributes(size: CGFloat, color: UInt32) -> [NSAttributedString.Key: Any] {
        let font = NoteCore.text(size)
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = size * line
        p.maximumLineHeight = size * line
        p.lineBreakMode = .byWordWrapping
        // A fixed line height sits the glyphs on its bottom (less the descender): raised to the
        // baseline the others use.
        return [.font: font, .foregroundColor: notebookColor(color), .paragraphStyle: p, .baselineOffset: size * (line - ascent) + font.descender]
    }

    /** How tall [text] set [width] wide at [size] is: its lines (an empty last one too), 1.35 × size each. */
    static func height(_ text: String, width: CGFloat, size: CGFloat) -> CGFloat {
        let storage = NSTextStorage(string: text.isEmpty ? " " : text, attributes: attributes(size: size, color: 0xff000000))
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container).height
        let lineHeight = size * line
        return max(lineHeight, (used / lineHeight).rounded() * lineHeight)
    }

    /** [t] drawn in [ctx], in the notebook's terms (y down). */
    static func draw(_ t: NotebookText, in ctx: CGContext) {
        guard t.rect.count == 4, !t.text.isEmpty else { return }
        let r = CGRect(x: CGFloat(t.rect[0]), y: CGFloat(t.rect[1]), width: CGFloat(t.rect[2]), height: CGFloat(t.rect[3]) + CGFloat(t.size) * line)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSAttributedString(string: t.text, attributes: attributes(size: CGFloat(t.size), color: t.color))
            .draw(with: r, options: [.usesLineFragmentOrigin])
        NSGraphicsContext.restoreGraphicsState()
    }

    /** Whether [p] (the notebook's terms) is on [t]'s box, give or take [slack]. */
    static func contains(_ t: NotebookText, _ p: CGPoint, slack: CGFloat = 3) -> Bool {
        guard t.rect.count == 4 else { return false }
        return CGRect(x: CGFloat(t.rect[0]), y: CGFloat(t.rect[1]), width: CGFloat(t.rect[2]), height: CGFloat(t.rect[3])).insetBy(dx: -slack, dy: -slack).contains(p)
    }
}

/**
 * Where a box is typed in: over it on the page, set as the box is (scaled to the page's zoom), with
 * its own undo while typing (the notebook's undo takes the whole edit once it's done).
 */
final class TextBoxEditor: NSTextView {
    var onChange: (String) -> Void = { _ in }
    var onDone: () -> Void = {}
    private let ownUndo = UndoManager()

    override var undoManager: UndoManager? { ownUndo }

    /** Esc: done. */
    override func cancelOperation(_ sender: Any?) { onDone() }

    override func didChangeText() {
        super.didChangeText()
        onChange(string)
    }

    /** Set as the box, at [scale] (screen points per page point). */
    func style(size: Float, color: UInt32, scale: CGFloat) {
        let a = TextBoxes.attributes(size: CGFloat(size) * scale, color: color)
        typingAttributes = a
        textStorage?.setAttributes(a, range: NSRange(location: 0, length: (string as NSString).length))
        insertionPointColor = notebookColor(color | 0xff000000)
    }

    static func make() -> TextBoxEditor {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let view = TextBoxEditor(frame: .zero, textContainer: container)
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.focusRingType = .none
        view.wantsLayer = true
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.7).cgColor
        return view
    }
}

// ---- the model's side: boxes kept by page, typed in, moved, undone ----

extension NotebookModel {
    /** A box being typed in: as it is now, and as it was before (none: new). */
    struct TextEdit {
        var box: NotebookText
        let before: NotebookText?
        /** Whether it's in the notebook yet (a new box goes in with its first character). */
        var put: Bool
    }

    /** A new box at [p] on [page] (its first line centred on the click), in the colour and size picked. */
    func newText(at p: CGPoint, on page: String, pageWidth: CGFloat) -> NotebookText {
        let size = size(of: .text)
        let width = max(60, min(260, pageWidth - p.x - 18))
        let line = CGFloat(size) * TextBoxes.line
        return NotebookText(id: UUID().uuidString.lowercased(), page: page, rect: [Float(p.x), Float(p.y - line / 2), Float(width), Float(line)], text: "", size: size, color: palette(for: .pen)[color % 4])
    }

    /** The boxes on [page]. */
    func texts(on page: String) -> [NotebookText] { Array((texts[page] ?? [:]).values) }

    /** Typing in [box] begins ([existing]: already in the notebook). */
    func beginText(_ box: NotebookText, existing: Bool) {
        endText()
        editingText = TextEdit(box: box, before: existing ? box : nil, put: existing)
        redraw(box.page)
    }

    /** What's typed now: put in the notebook as it goes (other devices see it as it's typed). */
    func typed(_ text: String) {
        guard var e = editingText else { return }
        let w = CGFloat(e.box.rect[2])
        e.box.text = text
        e.box.rect[3] = Float(TextBoxes.height(text, width: w, size: CGFloat(e.box.size)))
        if text.isEmpty {
            if e.put { notebook.edit([.removeText(id: e.box.id)]); texts[e.box.page]?[e.box.id] = nil; e.put = false }
        } else {
            notebook.edit([.putText(text: e.box)])
            texts[e.box.page, default: [:]][e.box.id] = e.box
            e.put = true
        }
        editingText = e
    }

    /** Typing done: an empty box goes; the whole edit is one undo. */
    func endText() {
        guard let e = editingText else { return }
        editingText = nil
        let after: NotebookText? = e.put && !e.box.text.isEmpty ? e.box : nil
        if after != e.before { recordTextUndo(before: e.before, after: after, name: e.before == nil ? "New Text" : after == nil ? "Delete Text" : "Typing") }
        redraw(e.box.page)
        textEditorEnded?()
    }

    /** [box] moved so its top-left is at [to]. */
    func moveText(_ box: NotebookText, to: CGPoint) {
        var moved = box
        moved.rect[0] = Float(to.x)
        moved.rect[1] = Float(to.y)
        notebook.edit([.putText(text: moved)])
        texts[box.page, default: [:]][box.id] = moved
        redraw(box.page)
        recordTextUndo(before: box, after: moved, name: "Move Text")
    }

    /** A text box from elsewhere (another device): put, changed or gone. */
    func textChanged(id: String, _ text: NotebookText?) {
        for (page, on) in texts where on[id] != nil { texts[page]?[id] = nil; redraw(page) }
        if let text { texts[text.page, default: [:]][id] = text; redraw(text.page) }
    }
}
