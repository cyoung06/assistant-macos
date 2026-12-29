import PDFKit
import SwiftUI

/**
 * Diagnostics (from a terminal only): `Assistant.app/Contents/MacOS/Assistant -checkNotebook <path>
 * [-notebookSnapshot <file.png>]` opens the notebook at <path> (a PDF in the drive) off screen as Files
 * would, writes a stroke on its first page with the mouse (the server writes the PDF), erases it again,
 * adds a grid page after it, bookmarks that and deletes it again (each seen by a second connection, as
 * another device would), prints what passed, and quits. With -notebookSnapshot, the first page with that stroke on it is drawn
 * to a PNG, as it shows.
 */
@MainActor
enum NotebookCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "-checkNotebook"), i + 1 < args.count else { return }
        // Each line as it's printed (a crash otherwise loses what's buffered).
        setvbuf(stdout, nil, _IOLBF, 0)
        Task {
            // A notebook of its own (a copy of the PDF given), to the trash afterwards.
            let api = AppModel.shared.api
            guard let path = try? await api.driveCopy(args[i + 1], "Projects/No project/zz-mac-notebook-test.pdf") else {
                print("✗ copies \(args[i + 1]) to write on"); print("NOTEBOOK CHECK: FAIL"); exit(1)
            }
            var ok = await run(path: path, snapshot: args.firstIndex(of: "-notebookSnapshot").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil })
            ok = await reopen(path: path) && ok
            try? await api.driveDelete(path)
            LiveCache(path: path).forget()
            print(ok ? "NOTEBOOK CHECK: PASS" : "NOTEBOOK CHECK: FAIL")
            exit(ok ? 0 : 1)
        }
    }

    private static func run(path: String, snapshot: String?) async -> Bool {
        var ok = true
        func check(_ what: String, _ passed: Bool) {
            print("\(passed ? "✓" : "✗") \(what)")
            ok = ok && passed
        }
        func wait(_ what: () -> Bool) async { for _ in 0..<100 where !what() { try? await Task.sleep(for: .milliseconds(100)) } }

        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 800, height: 1000), styleMask: [.titled], backing: .buffered, defer: false)
        // Dark, as the app usually is (and drawn on the window's own background in a snapshot).
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: NotebookView(path: path).background(Color(nsColor: .windowBackgroundColor)))
        window.orderFront(nil)
        var view: PDFView?
        let started = Date()
        for _ in 0..<600 {
            view = find(PDFView.self, in: window.contentView)
            if view?.document != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        print("  (shown after \(String(format: "%.2f", Date().timeIntervalSince(started))) s)")
        guard let view, let model = view.pageOverlayViewProvider as? NotebookModel, let doc = view.document, let page = doc.page(at: 0) else {
            check("opens the notebook live (status \((view?.pageOverlayViewProvider as? NotebookModel)?.status ?? "no view"))", false)
            return false
        }
        view.layoutDocumentView()
        view.go(to: page)
        var ink: PageInk?
        await wait { ink = find(PageInk.self, in: view); return ink?.page === page }
        guard let ink else { check("puts its ink over the first page", false); return false }
        check("opens the notebook live (\(model.status)): \(doc.pageCount) pages, \(model.strokes[ink.id]?.count ?? 0) strokes on the first", model.status == "Live")

        // A stroke across the top of the first page, with the mouse.
        let crop = page.bounds(for: .cropBox)
        let points = (0...10).map { k in CGPoint(x: crop.minX + crop.width * (0.2 + 0.05 * CGFloat(k)), y: crop.maxY - 40 - CGFloat(k)) }
        func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
            let inWindow = view.convert(view.convert(p, from: page), to: nil)
            return NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // These events don't go through the app, so there's no event to group undo by: each gesture is
        // its own undo group, as each real mouse event would be.
        view.undoManager?.groupsByEvent = false
        func gesture(_ moves: () -> Void) { view.undoManager?.beginUndoGrouping(); moves(); view.undoManager?.endUndoGrouping() }
        let before = Set((model.strokes[ink.id] ?? [:]).keys)
        model.tool = .pen
        model.color = 2
        // Where the mouse lands: the page's overlay, as PDFKit hit-tests it in markup mode.
        let hit = view.window?.contentView?.hitTest(view.window!.contentView!.convert(event(.leftMouseDown, points[0]).locationInWindow, from: nil))
        // PDFKit can make more than one overlay for a page (each is redrawn on a change): any of this page's.
        check("the pen goes to the page's overlay", (hit as? PageInk)?.id == ink.id)
        gesture {
            ink.mouseDown(with: event(.leftMouseDown, points[0]))
            for p in points.dropFirst() { ink.mouseDragged(with: event(.leftMouseDragged, p)) }
            ink.mouseUp(with: event(.leftMouseUp, points.last!))
        }
        let added = (model.strokes[ink.id] ?? [:]).values.filter { !before.contains($0.id) }
        check("writes a stroke where the mouse went (\(added.count) new)", added.count == 1 && abs(CGFloat(added.first?.points.first ?? 0) - (points[0].x - crop.minX)) < 1)
        guard let stroke = added.first else { return false }

        if let snapshot {
            try? await Task.sleep(for: .seconds(1))
            // The whole window as it shows: the bars, the tools, the pages.
            if let whole = window.contentView, let rep = whole.bitmapImageRepForCachingDisplay(in: whole.bounds) {
                whole.cacheDisplay(in: whole.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: snapshot))
            }
            check("drew it to \(snapshot)", FileManager.default.fileExists(atPath: snapshot))
        }

        check("the server writes it into the PDF", await written(path) { $0.contains(stroke.id) })

        // Erased with the eraser, swept across it.
        model.tool = .eraser
        let mid = points[5]
        gesture {
            ink.mouseDown(with: event(.leftMouseDown, CGPoint(x: mid.x, y: mid.y + 20)))
            ink.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: mid.x, y: mid.y - 20)))
            ink.mouseUp(with: event(.leftMouseUp, CGPoint(x: mid.x, y: mid.y - 20)))
        }
        check("erases it", model.strokes[ink.id]?[stroke.id] == nil)
        check("the server takes it out of the PDF", await written(path) { !$0.contains(stroke.id) })

        // Undo and redo (the window's, as Edit › Undo and ⌘Z): the erasing, then the writing.
        check("can undo the erasing", model.canUndo)
        model.undo()
        check("undoing puts the stroke back", model.strokes[ink.id]?[stroke.id] != nil)
        check("the server puts it back in the PDF", await written(path) { $0.contains(stroke.id) })
        model.redo()
        check("redoing erases it again", model.strokes[ink.id]?[stroke.id] == nil)
        model.undo()
        model.undo()
        check("undoing the writing takes it away (and it can be redone)", model.strokes[ink.id]?[stroke.id] == nil && model.canRedo)
        check("the server has it out of the PDF", await written(path) { !$0.contains(stroke.id) })

        // A thicker pen (the size put back as it was: it's kept between notebooks).
        let was = model.size(of: .pen)
        model.setSize(2, of: .pen)
        model.tool = .pen
        let before2 = Set((model.strokes[ink.id] ?? [:]).keys)
        gesture {
            ink.mouseDown(with: event(.leftMouseDown, points[0]))
            for p in points.dropFirst() { ink.mouseDragged(with: event(.leftMouseDragged, p)) }
            ink.mouseUp(with: event(.leftMouseUp, points.last!))
        }
        model.setSize(was, of: .pen)
        let thick = (model.strokes[ink.id] ?? [:]).values.filter { !before2.contains($0.id) }
        check("writes at the size picked (\(thick.first?.width ?? 0) pt)", thick.count == 1 && thick.first?.width == 2)
        model.undo()

        // A text box: clicked in with the text tool, typed in, seen by the server, moved, undone.
        model.tool = .text
        let at = CGPoint(x: crop.minX + 100, y: crop.maxY - 200)
        gesture {
            ink.mouseDown(with: event(.leftMouseDown, at))
            ink.mouseUp(with: event(.leftMouseUp, at))
        }
        let typing = find(TextBoxEditor.self, in: ink)
        check("the text tool opens a box to type in", typing != nil && model.editingText != nil)
        typing?.insertText("확률 HW3 · problem 2", replacementRange: NSRange(location: NSNotFound, length: 0))
        let box = model.editingText?.box
        check("what's typed is in the notebook (\(box?.text ?? "nothing"))", box.flatMap { model.texts[ink.id]?[$0.id]?.text } == "확률 HW3 · problem 2")
        gesture { model.endText() }
        if let snapshot, let whole = window.contentView, let rep = whole.bitmapImageRepForCachingDisplay(in: whole.bounds) {
            // The box as it shows once typed (drawn on the page, not in its editor).
            whole.cacheDisplay(in: whole.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: snapshot.replacingOccurrences(of: ".png", with: "-text.png")))
        }
        check("done typing, its editor goes", find(TextBoxEditor.self, in: ink) == nil && model.editingText == nil)
        if let box {
            check("the server writes it into the PDF", await written(path) { $0.contains(box.id) })
            // The arrow: the box picked and dragged to the right, then back with undo.
            model.tool = .select
            let grab = CGPoint(x: at.x + 10, y: at.y)
            gesture {
                ink.mouseDown(with: event(.leftMouseDown, grab))
                ink.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: grab.x + 30, y: grab.y)))
                ink.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: grab.x + 60, y: grab.y)))
                ink.mouseUp(with: event(.leftMouseUp, CGPoint(x: grab.x + 60, y: grab.y)))
            }
            let movedX = model.texts[ink.id]?[box.id]?.rect.first ?? 0
            check("the arrow selects it and drags it (x \(box.rect[0]) → \(movedX))", abs(movedX - box.rect[0] - 60) < 1 && model.selection == [Selected(kind: .text, id: box.id)])
            check("the server has it moved", await written(path) { $0.contains(box.id) })
            model.undo()
            check("undo puts it back where it was", abs((model.texts[ink.id]?[box.id]?.rect.first ?? 0) - box.rect[0]) < 1)

            // Its corner dragged out: twice as big (its text too).
            let frame = model.selectionBounds ?? .zero
            let corner = CGPoint(x: frame.maxX + 4, y: frame.maxY + 4)
            let far = CGPoint(x: frame.minX - 4 + (corner.x - frame.minX + 4) * 2, y: frame.minY - 4 + (corner.y - frame.minY + 4) * 2)
            func onPage(_ q: CGPoint) -> CGPoint { CGPoint(x: crop.minX + q.x, y: crop.maxY - q.y) }
            gesture {
                ink.mouseDown(with: event(.leftMouseDown, onPage(corner)))
                ink.mouseDragged(with: event(.leftMouseDragged, onPage(far)))
                ink.mouseUp(with: event(.leftMouseUp, onPage(far)))
            }
            let big = model.texts[ink.id]?[box.id]
            check("its corner scales it (size \(box.size) → \(big?.size ?? 0))", abs((big?.size ?? 0) - box.size * 2) < 0.5)
            model.undo()

            // A copy pasted beside it, then the copy deleted with the Delete key.
            model.select([Selected(kind: .text, id: box.id)], on: ink.id)
            model.copySelection()
            gesture { model.paste(on: ink.id) }
            let copies = model.texts(on: ink.id).filter { $0.id != box.id && $0.text == box.text }
            check("⌘C ⌘V puts a copy beside it, selected", copies.count == 1 && model.selection == [Selected(kind: .text, id: copies.first?.id ?? "")])
            let delete = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51)!
            gesture { ink.keyDown(with: delete) }
            check("Delete removes what's selected", model.texts(on: ink.id).count == 1 && model.texts[ink.id]?[box.id] != nil)

            // Dragged around on an empty spot: the box is selected; Delete; undo brings it back.
            let a0 = onPage(CGPoint(x: CGFloat(box.rect[0]) - 20, y: CGFloat(box.rect[1]) - 20)), a1 = onPage(CGPoint(x: CGFloat(box.rect[0]) + 40, y: CGFloat(box.rect[1]) + 10))
            gesture {
                ink.mouseDown(with: event(.leftMouseDown, a0))
                ink.mouseDragged(with: event(.leftMouseDragged, a1))
                ink.mouseUp(with: event(.leftMouseUp, a1))
            }
            check("dragging around it selects it", model.selection == [Selected(kind: .text, id: box.id)])
            gesture { ink.keyDown(with: delete) }
            check("and Delete removes it", model.texts[ink.id]?[box.id] == nil)
            model.undo()
            check("undo brings it back", model.texts[ink.id]?[box.id] != nil)
            gesture { model.deleteSelection() }
            check("the server takes it out of the PDF", await written(path) { !$0.contains(box.id) })
        }
        model.tool = .pen

        // Pages and bookmarks, as another device sees them.
        let other = NotebookDocument(path: path)
        do { try await other.open() } catch { check("opens it a second time", false); return false }
        let count = model.pageIds.count
        model.style = "grid"
        model.addPage()
        await wait { model.pageIds.count == count + 1 && model.current == 1 }
        let newPage = model.pageIds.count > 1 ? model.pageIds[1] : ""
        check("adds a grid page after the one in view, and shows it (page \(model.current + 1) of \(model.pageIds.count))", model.pageIds.count == count + 1 && model.current == 1)
        if let snapshot {
            try? await Task.sleep(for: .seconds(1))
            let second = snapshot.replacingOccurrences(of: ".png", with: "-added.png")
            // The whole window as it shows: the bars, the tools, the pages.
            if let whole = window.contentView, let rep = whole.bitmapImageRepForCachingDisplay(in: whole.bounds) {
                whole.cacheDisplay(in: whole.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: second))
            }
            check("drew the new page to \(second)", FileManager.default.fileExists(atPath: second))
        }
        await wait { other.pages.contains { $0.id == newPage } }
        check("another device gets it, a grid page", other.pages.first { $0.id == newPage }?.style == "grid")
        model.bookmark(true)
        await wait { other.bookmarks.contains(newPage) }
        check("another device gets its bookmark", other.bookmarks.contains(newPage))
        model.deletePage()
        await wait { !other.pages.contains { $0.id == newPage } }
        check("deletes it, its bookmark with it", model.pageIds.count == count && !other.pages.contains { $0.id == newPage } && !other.bookmarks.contains(newPage))
        await other.close()
        model.close()
        try? await Task.sleep(for: .milliseconds(500))
        return ok
    }

    /** Opened again, it's shown from what's kept on this Mac: at once, not after the server's answer. */
    private static func reopen(path: String) async -> Bool {
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 800, height: 1000), styleMask: [.titled], backing: .buffered, defer: false)
        // Closed below and kept by Swift: not also released by AppKit on closing.
        window.isReleasedWhenClosed = false
        let started = Date()
        window.contentView = NSHostingView(rootView: NotebookView(path: path))
        window.orderFront(nil)
        var shown: TimeInterval?
        for _ in 0..<300 {
            if find(PDFView.self, in: window.contentView)?.document != nil { shown = Date().timeIntervalSince(started); break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let ok = (shown ?? 99) < 1
        print("\(ok ? "✓" : "✗") opens again from what's kept on this Mac (\(shown.map { String(format: "%.0f ms", $0 * 1000) } ?? "not at all"))")
        (find(PDFView.self, in: window.contentView)?.pageOverlayViewProvider as? NotebookModel)?.close()
        try? await Task.sleep(for: .milliseconds(500))
        window.close()
        return ok
    }

    private static func find<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        if let v = view as? V { return v }
        for sub in view.subviews { if let v = find(type, in: sub) { return v } }
        return nil
    }

    /** Whether the drive's PDF comes to have stroke ids (its ink annotations' AssistantId) that pass [test], within ten seconds. */
    private static func written(_ path: String, _ test: (Set<String>) -> Bool) async -> Bool {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(500))
            guard let read = try? await AppModel.shared.api.driveRead(path), let pdf = PDFDocument(data: read.data) else { continue }
            var ids = Set<String>()
            for i in 0..<pdf.pageCount {
                for a in pdf.page(at: i)?.annotations ?? [] {
                    if let id = a.annotationKeyValues[PDFAnnotationKey(rawValue: "/AssistantId")] as? String { ids.insert(id) }
                }
            }
            if test(ids) { return true }
        }
        return false
    }
}
