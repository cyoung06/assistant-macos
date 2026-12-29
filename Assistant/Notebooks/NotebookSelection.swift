import AppKit

/**
 * The arrow: what's on a page (strokes, pictures, text boxes alike) picked, moved, scaled, deleted,
 * copied. Moves are kept as every app keeps them: a stroke's transform (its points stay as written),
 * a picture's or a text box's frame. Each change is one undo.
 */
struct Selected: Hashable {
    enum Kind { case stroke, image, text }
    let kind: Kind
    let id: String
}

/** Things on a page, whole: what a change was, before and after (for undo), or what's copied. */
struct PageItems {
    var strokes: [NotebookStroke] = []
    var images: [NotebookImage] = []
    var texts: [NotebookText] = []
    var isEmpty: Bool { strokes.isEmpty && images.isEmpty && texts.isEmpty }
}

/** What's copied (⌘C), to paste on any page of any notebook. */
@MainActor var notebookClipboard = PageItems()

extension NotebookModel {
    // ---- where things are ----

    /** [s]'s box on its page (moved as it was), its width included. */
    static func bounds(_ s: NotebookStroke) -> CGRect {
        let t = transform(of: s)
        var pts: [CGPoint] = s.outline.flatMap { poly in stride(from: 0, to: poly.count - 1, by: 2).map { CGPoint(x: CGFloat(poly[$0]), y: CGFloat(poly[$0 + 1])) } }
        if pts.isEmpty { pts = stride(from: 0, to: s.points.count - 2, by: 3).map { CGPoint(x: CGFloat(s.points[$0]), y: CGFloat(s.points[$0 + 1])) } }
        let moved = pts.map { $0.applying(t) }
        guard let x0 = moved.map(\.x).min(), let x1 = moved.map(\.x).max(), let y0 = moved.map(\.y).min(), let y1 = moved.map(\.y).max() else { return .null }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).insetBy(dx: -CGFloat(s.width) / 2, dy: -CGFloat(s.width) / 2)
    }

    static func transform(of s: NotebookStroke) -> CGAffineTransform {
        guard let t = s.transform, t.count == 6 else { return .identity }
        return CGAffineTransform(a: CGFloat(t[0]), b: CGFloat(t[1]), c: CGFloat(t[2]), d: CGFloat(t[3]), tx: CGFloat(t[4]), ty: CGFloat(t[5]))
    }

    static func frame(_ r: [Float]) -> CGRect {
        r.count == 4 ? CGRect(x: CGFloat(r[0]), y: CGFloat(r[1]), width: CGFloat(r[2]), height: CGFloat(r[3])) : .null
    }

    func bounds(_ item: Selected, on page: String) -> CGRect {
        switch item.kind {
        case .stroke: strokes[page]?[item.id].map(Self.bounds) ?? .null
        case .image: pictures[page]?[item.id].map { Self.frame($0.rect) } ?? .null
        case .text: texts[page]?[item.id].map { Self.frame($0.rect) } ?? .null
        }
    }

    /** What's selected, as it is now (gone ones left out). */
    var selectedItems: PageItems {
        guard let page = selectionPage else { return PageItems() }
        var out = PageItems()
        for item in selection {
            switch item.kind {
            case .stroke: if let s = strokes[page]?[item.id] { out.strokes.append(s) }
            case .image: if let i = pictures[page]?[item.id] { out.images.append(i) }
            case .text: if let t = texts[page]?[item.id] { out.texts.append(t) }
            }
        }
        return out
    }

    /** The box around what's selected (none: nothing is). */
    var selectionBounds: CGRect? {
        guard let page = selectionPage else { return nil }
        let r = selection.map { bounds($0, on: page) }.filter { !$0.isNull }.reduce(CGRect.null) { $0.union($1) }
        return r.isNull ? nil : r
    }

    /** The topmost thing at [p] on [page]: a text box, then a picture... no, text and ink over pictures. */
    func item(at p: CGPoint, on page: String, slack: CGFloat) -> Selected? {
        if let t = texts(on: page).first(where: { TextBoxes.contains($0, p, slack: slack) }) { return Selected(kind: .text, id: t.id) }
        if let s = (strokes[page] ?? [:]).values.first(where: { hits($0, Float(p.x), Float(p.y), Float(slack)) }) { return Selected(kind: .stroke, id: s.id) }
        if let i = (pictures[page] ?? [:]).values.first(where: { Self.frame($0.rect).contains(p) }) { return Selected(kind: .image, id: i.id) }
        return nil
    }

    /** Everything on [page] touching [r]. */
    func items(in r: CGRect, on page: String) -> Set<Selected> {
        var out = Set<Selected>()
        for s in (strokes[page] ?? [:]).values where Self.bounds(s).intersects(r) { out.insert(Selected(kind: .stroke, id: s.id)) }
        for i in (pictures[page] ?? [:]).values where Self.frame(i.rect).intersects(r) { out.insert(Selected(kind: .image, id: i.id)) }
        for t in texts(on: page) where Self.frame(t.rect).intersects(r) { out.insert(Selected(kind: .text, id: t.id)) }
        return out
    }

    func select(_ items: Set<Selected>, on page: String) {
        if let old = selectionPage, old != page { redraw(old) }
        selection = items
        selectionPage = items.isEmpty ? nil : page
        redraw(page)
    }

    func selectNone() {
        guard let page = selectionPage else { selection = []; return }
        selection = []
        selectionPage = nil
        redraw(page)
    }

    // ---- changing them ----

    /** [base] (what was selected, as it was) moved and scaled by [m]: strokes by their transform, pictures and text boxes by their frames. */
    static func applying(_ m: CGAffineTransform, to base: PageItems) -> PageItems {
        let scale = hypot(m.a, m.b)
        var out = base
        out.strokes = base.strokes.map { s in
            var s = s
            let t = transform(of: s).concatenating(m)
            s.transform = [Float(t.a), Float(t.b), Float(t.c), Float(t.d), Float(t.tx), Float(t.ty)]
            return s
        }
        out.images = base.images.map { i in
            var i = i
            let r = frame(i.rect).applying(m)
            i.rect = [Float(r.minX), Float(r.minY), Float(r.width), Float(r.height)]
            return i
        }
        out.texts = base.texts.map { t in
            var t = t
            let o = CGPoint(x: CGFloat(t.rect[0]), y: CGFloat(t.rect[1])).applying(m)
            t.size = Float(CGFloat(t.size) * scale)
            let w = CGFloat(t.rect[2]) * scale
            t.rect = [Float(o.x), Float(o.y), Float(w), Float(TextBoxes.height(t.text, width: w, size: CGFloat(t.size)))]
            return t
        }
        return out
    }

    /** [items] shown as they are, here only (while dragging; [commit] sends them). */
    func show(_ items: PageItems, on page: String) {
        for s in items.strokes { strokes[page]?[s.id] = s }
        for i in items.images { pictures[page]?[i.id] = i }
        for t in items.texts { texts[page]?[t.id] = t }
        redraw(page)
    }

    /** [before] became [after] here: sent to the notebook, one undo ([name]). */
    func commit(before: PageItems, after: PageItems, name: String) {
        apply(from: before, to: after)
        recordItemsUndo(before: before, after: after, name: name)
    }

    /** What's in [from] and not in [to] taken away; what's in [to] put (new or changed). */
    private func apply(from: PageItems, to: PageItems) {
        var edits: [NotebookEdit] = []
        let keepS = Set(to.strokes.map(\.id)), keepI = Set(to.images.map(\.id)), keepT = Set(to.texts.map(\.id))
        for s in from.strokes where !keepS.contains(s.id) { edits.append(.removeStroke(id: s.id)); strokes[s.page]?[s.id] = nil; redraw(s.page) }
        for i in from.images where !keepI.contains(i.id) { edits.append(.removeImage(id: i.id)); pictures[i.page]?[i.id] = nil; redraw(i.page) }
        for t in from.texts where !keepT.contains(t.id) { edits.append(.removeText(id: t.id)); texts[t.page]?[t.id] = nil; redraw(t.page) }
        for s in to.strokes where pageIds.contains(s.page) { edits.append(.putStroke(stroke: s)); strokes[s.page, default: [:]][s.id] = s; redraw(s.page) }
        for i in to.images where pageIds.contains(i.page) { edits.append(.putImage(image: i)); putPicture(i); redraw(i.page) }
        for t in to.texts where pageIds.contains(t.page) { edits.append(.putText(text: t)); texts[t.page, default: [:]][t.id] = t; redraw(t.page) }
        if !edits.isEmpty { notebook.edit(edits) }
    }

    func recordItemsUndo(before: PageItems, after: PageItems, name: String) {
        guard let undo = undoManagerForEdits else { return }
        undo.registerUndo(withTarget: self) { model in model.revertItems(to: before, from: after, name: name) }
        undo.setActionName(name)
        undoChanged()
    }

    private func revertItems(to: PageItems, from: PageItems, name: String) {
        endText()
        apply(from: from, to: to)
        // What's selected follows: what's back is what's selected.
        if let page = (to.strokes.first?.page ?? to.images.first?.page ?? to.texts.first?.page), !to.isEmpty {
            select(Set(to.strokes.map { Selected(kind: .stroke, id: $0.id) } + to.images.map { Selected(kind: .image, id: $0.id) } + to.texts.map { Selected(kind: .text, id: $0.id) }), on: page)
        } else { selectNone() }
        undoManagerForEdits?.registerUndo(withTarget: self) { model in model.revertItems(to: from, from: to, name: name) }
        undoManagerForEdits?.setActionName(name)
        undoChanged()
    }

    func deleteSelection() {
        let items = selectedItems
        guard !items.isEmpty else { return }
        selectNone()
        commit(before: items, after: PageItems(), name: "Delete")
    }

    func copySelection() {
        let items = selectedItems
        if !items.isEmpty { notebookClipboard = items }
    }

    /** What's copied, put on [page] as new things (a little down and right of where it was, if that's this page), and selected. */
    func paste(on page: String) {
        let c = notebookClipboard
        guard !c.isEmpty else { return }
        let same = (c.strokes.first?.page ?? c.images.first?.page ?? c.texts.first?.page) == page
        let shift = same ? CGAffineTransform(translationX: 14, y: 14) : .identity
        var copy = Self.applying(shift, to: c)
        func fresh() -> String { UUID().uuidString.lowercased() }
        copy.strokes = copy.strokes.map { var s = $0; s.id = fresh(); s.page = page; return s }
        copy.images = copy.images.map { var i = $0; i.id = fresh(); i.page = page; return i }
        copy.texts = copy.texts.map { var t = $0; t.id = fresh(); t.page = page; return t }
        commit(before: PageItems(), after: copy, name: "Paste")
        select(Set(copy.strokes.map { Selected(kind: .stroke, id: $0.id) } + copy.images.map { Selected(kind: .image, id: $0.id) } + copy.texts.map { Selected(kind: .text, id: $0.id) }), on: page)
        // Pasting again puts the next one a little further on.
        notebookClipboard = Self.applying(shift, to: c)
    }

    func duplicateSelection() {
        guard let page = selectionPage else { return }
        let was = notebookClipboard
        copySelection()
        paste(on: page)
        notebookClipboard = was
    }
}
