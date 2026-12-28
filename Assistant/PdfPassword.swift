import AppKit
import PDFKit

/**
 * Uploads of PDFs that need a password to open: the password asked for, and (unless turned off) an
 * unlocked copy uploaded instead, so every device opens it without one. The file on this Mac is left
 * as it is; skipped, or with "Remove the password" off, the PDF goes up as it is.
 */
@MainActor
enum PdfPassword {
    /** What to upload for [url]: itself, or an unlocked copy of it (a temporary file; [done] removes it). */
    static func prepared(_ url: URL) -> (url: URL, done: () -> Void) {
        let unchanged = (url, {})
        guard url.pathExtension.lowercased() == "pdf", let doc = PDFDocument(url: url), doc.isLocked else { return unchanged }
        var wrong = false
        while true {
            guard let (password, remove) = ask(url.lastPathComponent, wrong: wrong), remove else { return unchanged }
            guard doc.unlock(withPassword: password) else { wrong = true; continue }
            guard let data = unlocked(doc) else { return unchanged }
            let copy = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: url.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: copy)
            } catch { return unchanged }
            return (copy, { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) })
        }
    }

    /**
     * [doc] (unlocked) saved without its password. Saving the document itself keeps the encryption, so
     * its pages go into a new one, with its details and contents (links stay with their pages).
     */
    static func unlocked(_ doc: PDFDocument) -> Data? {
        let fresh = PDFDocument()
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i)?.copy() as? PDFPage else { return nil }
            fresh.insert(page, at: fresh.pageCount)
        }
        fresh.documentAttributes = doc.documentAttributes
        fresh.outlineRoot = doc.outlineRoot
        guard let data = fresh.dataRepresentation(), let check = PDFDocument(data: data), !check.isEncrypted, check.pageCount == doc.pageCount else { return nil }
        return data
    }

    /** The password for [name] and whether to remove it; nil: upload it as it is. */
    private static func ask(_ name: String, wrong: Bool) -> (String, Bool)? {
        let alert = NSAlert()
        alert.messageText = wrong ? "That password didn't open “\(name)”." : "“\(name)” needs a password to open."
        alert.informativeText = "With its password, it's uploaded without one, so it opens anywhere without asking. The file on this Mac stays as it is."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        field.placeholderString = "Password"
        let remove = NSButton(checkboxWithTitle: "Remove the password", target: nil, action: nil)
        remove.state = .on
        remove.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        box.addSubview(field)
        box.addSubview(remove)
        alert.accessoryView = box
        alert.addButton(withTitle: "Upload")
        alert.addButton(withTitle: "Upload As It Is")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return (field.stringValue, remove.state == .on)
    }
}
