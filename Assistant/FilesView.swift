import AVKit
import PDFKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

/** A row of the folder tree: an entry, or "Loading…" inside a folder not listed yet. */
private struct TreeItem: Identifiable, Hashable {
    let id: String
    let entry: DriveEntry?
    var kids: [TreeItem]?
}

/** Where each storage was left (the selected path), so going elsewhere and back keeps it. */
@MainActor private var lastSelection: [String: String] = [:]

/**
 * Projects' storage like a small code editor: the folder tree on the left, what's selected on the
 * right (a file shown as itself, a folder as icons). Right-click for everything; drag to move (⌥
 * copies), out to Finder, or in from it; ⌘C ⌘X ⌘V and ⌫ work on the selection.
 */
struct FilesView: View {
    /** The top shown: a project's folder, or nil for every project's storage. */
    let root: String?
    let rootName: String

    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = DriveStore.shared
    @Environment(\.openWindow) private var openWindow
    @State private var selection: String?
    @State private var renaming: DriveEntry?
    @State private var newName = ""
    @State private var naming: String?
    @State private var showingTrash = false
    /** The export sheet: for this folder, starting with that file. */
    @State private var exporting: ExportTarget?

    private var top: String { root ?? "Projects/" }
    private var selected: DriveEntry? { selection.flatMap { store.entries[$0] } }
    /** Where new things go: the selected folder, or the selected file's. */
    private var here: String { selected.map { $0.folder ? $0.path : driveParent($0.path) } ?? top }

    var body: some View {
        SplitView(leadingWidth: (220, 280, 520), trailingMinWidth: 360) {
            // Hosted by AppKit's split view, outside this view's environment: the model is passed in again.
            VStack(spacing: 0) {
                quick
                tree
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).environmentObject(model)
        } trailing: {
            preview.frame(maxWidth: .infinity, maxHeight: .infinity).environmentObject(model)
        }
        .navigationTitle(rootName)
        .task(id: top) {
            selection = lastSelection[top]
            await store.load(top)
            await store.loadQuick()
        }
        .onChange(of: selection) { _, s in lastSelection[top] = s }
        // A link followed in a note: the file it points to, selected (its folder listed first).
        .onReceive(NotificationCenter.default.publisher(for: .driveReveal)) { note in
            guard let path = note.object as? String, path.hasPrefix(top) else { return }
            Task {
                var folder = top
                for part in path.dropFirst(top.count).split(separator: "/").dropLast() {
                    folder += part + "/"
                    store.ensure(folder)
                }
                await store.load(driveParent(path))
                selection = path
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button { upload(into: here) } label: { Label("Upload", systemImage: "square.and.arrow.up") }.disabled(driveReadOnly(here))
                Button { newName = ""; naming = here } label: { Label("New Folder", systemImage: "folder.badge.plus") }.disabled(driveReadOnly(here))
                Button { newMarkdown(in: here) } label: { Label("New Markdown File", systemImage: "doc.badge.plus") }.disabled(driveReadOnly(here))
                Button { Task { await store.reloadAll() } } label: { Label("Reload", systemImage: "arrow.triangle.2.circlepath") }
                Button { showingTrash = true } label: { Label("Trash", systemImage: "trash") }.help("What was deleted (kept 30 days)")
            }
        }
        .sheet(isPresented: $showingTrash) { TrashView() }
        .sheet(item: $exporting) { t in ExportView(folder: t.folder, first: t.first) { saved in selection = saved } }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let e = renaming { Task { await store.rename(e, to: newName) } } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New Folder", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $newName)
            Button("Create") { if let f = naming { Task { await store.makeFolder(newName, in: f) } } }
            Button("Cancel", role: .cancel) {}
        }
    }

    /** To the trash (kept 30 days; put back from Trash): no asking first. */
    private func moveToTrash(_ e: DriveEntry) {
        if selection == e.path { selection = nil }
        Task { await store.delete(e) }
    }

    // ---- the tree ----

    private func items(_ folder: String) -> [TreeItem] {
        (store.children[folder] ?? []).sortedForDisplay(in: folder, projects: model.data.projects).map { e in
            guard e.folder else { return TreeItem(id: e.path, entry: e, kids: nil) }
            guard store.children[e.path] != nil else { return TreeItem(id: e.path, entry: e, kids: [TreeItem(id: e.path + "\u{1}", entry: nil, kids: nil)]) }
            let kids = items(e.path)
            return TreeItem(id: e.path, entry: e, kids: kids.isEmpty ? nil : kids)
        }
    }

    /** Starred files and folders, then the ones opened lately (those under the top shown): a click away. */
    @ViewBuilder private var quick: some View {
        let starred = store.starred.filter { $0.hasPrefix(top) }
        let recent = store.recent.filter { $0.hasPrefix(top) && !$0.hasSuffix("/") }
        if !starred.isEmpty || !recent.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                if !starred.isEmpty { quickHeading("Starred"); ForEach(starred, id: \.self) { quickRow($0) } }
                if !recent.isEmpty { quickHeading("Recent"); ForEach(recent, id: \.self) { quickRow($0) } }
            }
            .padding(.vertical, 6)
            Divider()
        }
    }

    private func quickHeading(_ title: String) -> some View {
        Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).padding(.horizontal, 12).padding(.top, 4)
    }

    private func quickRow(_ path: String) -> some View {
        let folder = path.hasSuffix("/")
        let name = path.split(separator: "/").last.map(String.init) ?? path
        let where_ = String(driveParent(path).dropFirst(top.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return Button {
            NotificationCenter.default.post(name: .driveReveal, object: path)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: folder ? "folder" : driveIcon(driveKind(name, folder: false))).foregroundStyle(.secondary).frame(width: 16)
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if !where_.isEmpty { Text(where_).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head) }
            }
            .padding(.horizontal, 12).padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(selection == path ? Color.accentColor.opacity(0.18) : .clear)
        .help(path)
    }

    private var tree: some View {
        List(items(top), children: \.kids, selection: $selection) { item in
            if let e = item.entry {
                row(e)
            } else {
                // A folder opened before it's listed: listing it replaces this.
                Text("Loading…").foregroundStyle(.secondary).onAppear { store.ensure(String(item.id.dropLast())) }
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            menu(ids.first.flatMap { store.entries[$0] }, folder: top)
        } primaryAction: { ids in
            if let e = ids.first.flatMap({ store.entries[$0] }), !e.folder { Task { await store.openExternally(e) } }
        }
        .onCopyCommand {
            guard let e = selected else { return [] }
            store.clip = (e.path, false)
            return [NSItemProvider(object: e.path as NSString)]
        }
        .onCutCommand {
            guard let e = selected, !driveFixed(e.path) else { return [] }
            store.clip = (e.path, true)
            return [NSItemProvider(object: e.path as NSString)]
        }
        .onPasteCommand(of: [.fileURL, .plainText]) { providers in
            if store.clip != nil { Task { await store.paste(into: here) } } else { _ = store.accept(providers, into: here) }
        }
        .onDeleteCommand { if let e = selected, !driveFixed(e.path) { moveToTrash(e) } }
        .onDrop(of: [.driveItem, .fileURL], isTargeted: nil) { store.accept($0, into: top) }
        .overlay(alignment: .bottom) { errorBar }
    }

    private func row(_ e: DriveEntry) -> some View {
        Label {
            Text(e.name).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(systemName: driveIcon(driveKind(e.name, folder: e.folder))).foregroundStyle(tint(e))
        }
        .help(e.path)
        // A List row's drag data: .onDrag here takes the list's clicks (rows select late, or not at all).
        .itemProvider { DriveStore.provider(e) }
        .onDrop(of: e.folder ? [.driveItem, .fileURL] : [], isTargeted: nil) { store.accept($0, into: e.path) }
    }

    /** Project folders in their project's colour; other folders in the accent colour. */
    private func tint(_ e: DriveEntry) -> Color {
        guard e.folder else { return .secondary }
        if e.path.hasPrefix("Projects/"), e.path.split(separator: "/").count == 2, let p = model.data.projects.first(where: { folderName($0.name) == e.name }) {
            return Color(hex: p.color)
        }
        return .accentColor
    }

    private var errorBar: some View {
        Group {
            if let error = store.error {
                Text(error).font(.caption).foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.red.opacity(0.85), in: Capsule()).padding(8)
                    .onTapGesture { store.error = nil }
            }
        }
    }

    // ---- what's selected ----

    @ViewBuilder private var preview: some View {
        if let e = selected, !e.folder, driveKind(e.name, folder: false) == .markdown {
            NoteView(path: e.path)
        } else if let e = selected, !e.folder {
            FilePreview(entry: e)
        } else {
            folderGrid(selected?.path ?? top, name: selected?.name ?? rootName)
        }
    }

    private func folderGrid(_ folder: String, name: String) -> some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(name).font(.headline).lineLimit(1)
                if driveReadOnly(folder) { Text("From PLMS · read-only (copy files out to change them)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
            }
            .padding(10)
            Divider()
            ScrollView {
                let list = (store.children[folder] ?? []).sortedForDisplay(in: folder, projects: model.data.projects)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 10)], spacing: 10) {
                    ForEach(list) { e in tile(e) }
                }
                .padding(14)
                if store.children[folder]?.isEmpty == true {
                    Text(driveReadOnly(folder) ? "Nothing here." : "Nothing here yet. Drop files here to upload them.").foregroundStyle(.secondary).padding()
                }
            }
            .contextMenu { menu(nil, folder: folder) }
            .onDrop(of: [.driveItem, .fileURL], isTargeted: nil) { store.accept($0, into: folder) }
        }
        .task(id: folder) { store.ensure(folder) }
    }

    private func tile(_ e: DriveEntry) -> some View {
        VStack(spacing: 6) {
            Thumbnail(entry: e, tint: tint(e)).frame(height: 76)
            Text(e.name).font(.callout).lineLimit(2).multilineTextAlignment(.center).truncationMode(.middle)
            if !e.folder { Text(driveSize(e.size)).font(.caption2).foregroundStyle(.tertiary) }
        }
        .frame(width: 116)
        .padding(8)
        .background(selection == e.path ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .help(e.name)
        .onTapGesture(count: 2) { if e.folder { selection = e.path } else { Task { await store.openExternally(e) } } }
        .onTapGesture { selection = e.path }
        .contextMenu { menu(e, folder: driveParent(e.path)) }
        .onDrag { DriveStore.provider(e) }
        .onDrop(of: e.folder ? [.driveItem, .fileURL] : [], isTargeted: nil) { store.accept($0, into: e.path) }
    }

    // ---- the right-click menu ----

    @ViewBuilder private func menu(_ e: DriveEntry?, folder: String) -> some View {
        let target = e.map { $0.folder ? $0.path : driveParent($0.path) } ?? folder
        if let e {
            if !e.folder {
                Button("Open", systemImage: "arrow.up.forward.app") { Task { await store.openExternally(e) } }
                if driveKind(e.name, folder: false) == .markdown { Button("Open in New Window", systemImage: "macwindow.badge.plus") { openWindow(id: "note", value: e.path) } }
                Button("Download to Downloads", systemImage: "arrow.down.circle") { Task { await store.saveToDownloads(e) } }
                Divider()
            }
            Button(store.starred.contains(e.path) ? "Unstar" : "Star", systemImage: store.starred.contains(e.path) ? "star.slash" : "star") {
                Task { await store.star(e.path, !store.starred.contains(e.path)) }
            }
            Button("Copy", systemImage: "doc.on.doc") { store.clip = (e.path, false) }
            if !driveFixed(e.path) { Button("Cut", systemImage: "scissors") { store.clip = (e.path, true) } }
        }
        if let clip = store.clip, !driveReadOnly(target) {
            Button("Paste “\(clip.path.split(separator: "/").last ?? "")”", systemImage: "doc.on.clipboard") { Task { await store.paste(into: target) } }
        }
        if let e, !driveReadOnly(driveParent(e.path)), !(e.path.hasPrefix("Projects/") && e.path.split(separator: "/").count <= 2) {
            Button("Duplicate", systemImage: "plus.square.on.square") { Task { await store.duplicate(e) } }
        }
        if !driveReadOnly(target) {
            Divider()
            Button("New Folder…", systemImage: "folder.badge.plus") { newName = ""; naming = target }
            Button("New Markdown File", systemImage: "doc.badge.plus") { newMarkdown(in: target) }
            Button("Upload…", systemImage: "arrow.up.doc") { upload(into: target) }
        }
        // One PDF to hand in, of this folder's (or the file's folder's) notebooks, PDFs and notes.
        if e == nil || e!.folder || [.pdf, .markdown].contains(driveKind(e!.name, folder: false)) {
            Divider()
            Button("Export as PDF…", systemImage: "doc.richtext") { exporting = ExportTarget(folder: target, first: e.flatMap { $0.folder ? nil : $0.path }) }
        }
        if let e {
            Divider()
            Button("Copy Path", systemImage: "link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(e.path, forType: .string)
            }
            if !driveFixed(e.path) {
                Divider()
                Button("Rename…", systemImage: "pencil") { newName = e.name; renaming = e }
                Button("Move to Trash", systemImage: "trash", role: .destructive) { moveToTrash(e) }
            }
        }
    }

    private func newMarkdown(in folder: String) {
        Task { if let path = await store.newMarkdown(in: folder) { selection = path } }
    }

    private func upload(into folder: String) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Upload"
        guard panel.runModal() == .OK else { return }
        Task { await store.upload(panel.urls, into: folder) }
    }
}

/** Folders as the server lists them (folders first); project folders in the app's order, No project last. */
private extension Array where Element == DriveEntry {
    func sortedForDisplay(in folder: String, projects: [Project]) -> [DriveEntry] {
        guard folder == "Projects/" else { return self }
        let order = projects.map { folderName($0.name) }
        return sorted { a, b in
            if (a.name == "No project") != (b.name == "No project") { return b.name == "No project" }
            let x = order.firstIndex(of: a.name) ?? Int.max, y = order.firstIndex(of: b.name) ?? Int.max
            return x != y ? x < y : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

/** A project's folder name (as the server makes it file-safe). */
private func folderName(_ project: String) -> String {
    var name = project.replacingOccurrences(of: #"[/\\:*?"<>|\u{0}-\u{1f}]"#, with: " ", options: .regularExpression)
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    while name.hasSuffix(".") { name.removeLast() }
    return name
}

/** A project's own storage, for its page. */
struct ProjectFilesView: View {
    let projectId: String
    let name: String
    @EnvironmentObject private var model: AppModel
    @State private var folder: String?
    @State private var error: String?

    var body: some View {
        Group {
            if let folder { FilesView(root: folder, rootName: name) }
            else if let error { Text("Couldn't reach the drive: \(error)").foregroundStyle(.secondary) }
            else { ProgressView() }
        }
        .task(id: projectId) {
            folder = nil
            do { folder = try await model.api.driveProjectFolder(projectId) } catch { self.error = error.localizedDescription }
        }
    }
}

// ---- icons and previews ----

/** A PDF's first page or an image itself; an icon for anything else (or until it loads). */
private struct Thumbnail: View {
    let entry: DriveEntry
    let tint: Color

    var body: some View {
        let kind = driveKind(entry.name, folder: entry.folder)
        let api = AppModel.shared.api
        switch kind {
        case .pdf, .image:
            AsyncImage(url: kind == .pdf ? api.driveThumbURL(entry) : api.driveFileURL(entry.path)) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(.quaternary))
                } else {
                    icon(kind)
                }
            }
        default:
            icon(kind)
        }
    }

    private func icon(_ kind: DriveKind) -> some View {
        Image(systemName: kind == .folder ? "folder.fill" : driveIcon(kind)).font(.system(size: 40)).foregroundStyle(kind == .folder ? tint : .secondary)
    }
}

/** Text files larger than this aren't shown (opened in their app instead). */
private let textLimit: Int64 = 2 << 20

/** A file shown as itself: PDFs, images, video and audio, text and Markdown; Quick Look for the rest. */
struct FilePreview: View {
    let entry: DriveEntry
    @ObservedObject private var store = DriveStore.shared
    @State private var file: URL?
    @State private var text: String?
    @State private var image: NSImage?
    @State private var pdf: PDFDocument?
    @State private var player: AVPlayer?
    @State private var failed: String?
    /** A PDF written on here, live (see NotebookView). */
    @State private var writing = false
    /** A course PDF's copy to write on, or (for a copy) its course file, updated since or not. */
    @State private var annotation: Annotation?
    @State private var annotating = false
    @State private var carrying = false

    private var kind: DriveKind { driveKind(entry.name, folder: false) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                // The file's icon and name drag it (to Finder, another folder, another app), as a
                // document window's title does; what's shown below keeps its own drags (a pen on a page).
                HStack(spacing: 8) {
                    Image(systemName: driveIcon(kind)).foregroundStyle(.secondary)
                    Text(entry.name).font(.headline).lineLimit(1).truncationMode(.middle)
                }
                .contentShape(Rectangle())
                .onDrag { DriveStore.provider(entry) }
                .help("Drag to move or copy this file")
                Text(driveSize(entry.size)).font(.caption).foregroundStyle(.secondary)
                if driveReadOnly(entry.path) { Text("From PLMS · read-only").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if kind == .pdf && driveReadOnly(entry.path) {
                    IconButton(annotation == nil ? "Annotate (write on a copy in the project's Notes)" : "Open My Notes", symbol: annotation == nil ? "pencil.tip.crop.circle.badge.plus" : "pencil.tip.crop.circle") { annotate() }
                        .disabled(annotating)
                }
                if kind == .pdf && !driveReadOnly(entry.path) {
                    IconToggle("Write on It (live with your other devices)", symbol: "pencil.and.scribble", isOn: $writing)
                }
                IconButton("Open in Its App", symbol: "arrow.up.forward.app") { Task { await store.openExternally(entry) } }
                IconButton("Download to Downloads", symbol: "arrow.down.circle") { Task { await store.saveToDownloads(entry) } }
            }
            .padding(10)
            Divider()
            if let a = annotation, a.copy == entry.path, a.sourceChanged { updated(a) }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            LinkedFrom(path: entry.path)
        }
        .task(id: entry) { await load() }
        .onDisappear { player?.pause() }
    }

    /** Writes on the course PDF in a copy (made the first time), opened ready to write. */
    private func annotate() {
        annotating = true
        Task {
            defer { annotating = false }
            do {
                let a = try await AppModel.shared.api.driveAnnotate(entry.path)
                store.writeOnOpen.insert(a.copy)
                NotificationCenter.default.post(name: .driveReveal, object: a.copy)
            } catch {
                store.error = error.localizedDescription
            }
        }
    }

    /** The course file was updated on PLMS: carry the writing over to it, or keep the copy as it is. */
    private func updated(_ a: Annotation) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.tint)
            Text("**\(a.source.split(separator: "/").last.map(String.init) ?? a.source)** was updated on PLMS. Carry your writing over? Each page goes to the new page with its text; pages taken out are kept at the end.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(carrying ? "Carrying Over…" : "Carry Over") {
                carrying = true
                Task {
                    defer { carrying = false }
                    do {
                        try await AppModel.shared.api.driveCarryOver(a.copy)
                        annotation = try? await AppModel.shared.api.driveAnnotation(entry.path)
                        // Shown again as it is now (if not written on live, where it's come in already).
                        if !writing { await load() }
                    } catch { store.error = error.localizedDescription }
                }
            }
            .buttonStyle(.borderedProminent).disabled(carrying)
            Button("Keep as It Is") {
                Task {
                    try? await AppModel.shared.api.driveKeepAnnotation(a.copy)
                    annotation = try? await AppModel.shared.api.driveAnnotation(entry.path)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.1))
    }

    @ViewBuilder private var content: some View {
        if kind == .pdf && writing {
            NotebookView(path: entry.path).id(entry.path)
        } else if let failed {
            Text("Couldn't open this: \(failed)").foregroundStyle(.secondary)
        } else if let player {
            VideoPlayer(player: player)
        } else if let file {
            switch kind {
            case .pdf:
                if let pdf { PDFPreview(document: pdf, path: entry.path) } else { QuickLookPreview(url: file) }
            case .image:
                if let image { ScrollView([.horizontal, .vertical]) { Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: image.size.width) }.padding() }
                else { QuickLookPreview(url: file) }
            case .video, .audio: QuickLookPreview(url: file)
            case .markdown, .text:
                if let text {
                    ScrollView {
                        Group {
                            if kind == .markdown, let md = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                                Text(md)
                            } else {
                                Text(text).font(.system(.body, design: .monospaced))
                            }
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                } else {
                    QuickLookPreview(url: file)
                }
            case .folder, .other: QuickLookPreview(url: file)
            }
        } else if (kind == .text || kind == .markdown) && entry.size > textLimit {
            Text("Too large to show here. Open it instead.").foregroundStyle(.secondary)
        } else {
            ProgressView()
        }
    }

    private func load() async {
        store.opened(entry.path)
        file = nil; text = nil; image = nil; pdf = nil; failed = nil; annotation = nil
        writing = store.writeOnOpen.remove(entry.path) != nil
        if kind == .pdf { Task { annotation = try? await AppModel.shared.api.driveAnnotation(entry.path) } }
        player?.pause(); player = nil
        // Video and audio play as they arrive (the drive serves ranges): not downloaded first.
        if kind == .video || kind == .audio {
            player = AVPlayer(url: AppModel.shared.api.driveFileURL(entry.path))
            return
        }
        if (kind == .text || kind == .markdown) && entry.size > textLimit { return }
        do {
            let url = try await store.local(entry)
            // Read and decoded off the main thread, so other files can be picked meanwhile.
            let kind = kind
            let opened = await Task.detached(priority: .userInitiated) { () -> (String?, NSImage?, PDFDocument?) in
                switch kind {
                case .text, .markdown: ((try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)), nil, nil)
                case .image: (nil, NSImage(contentsOf: url), nil)
                case .pdf: (nil, nil, PDFDocument(url: url))
                default: (nil, nil, nil)
                }
            }.value
            guard !Task.isCancelled else { return }
            (text, image, pdf) = opened
            file = url
        } catch {
            if !Task.isCancelled { failed = error.localizedDescription }
        }
    }
}

/** A PDF, opened at the page it was left at (on any device), the page kept as it turns. */
private struct PDFPreview: NSViewRepresentable {
    let document: PDFDocument
    let path: String

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = document
        context.coordinator.attach(view, path: path)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document; context.coordinator.attach(view, path: path) }
    }

    func makeCoordinator() -> PlaceKeeper { PlaceKeeper() }
}

/** Puts a PDF view at the page its file was left at, and keeps the page as it turns. */
@MainActor
final class PlaceKeeper {
    private var observer: NSObjectProtocol?
    private var keeping: Task<Void, Never>?
    private var placing = false

    func attach(_ view: PDFView, path: String) {
        observer.map(NotificationCenter.default.removeObserver)
        placing = true
        Task { @MainActor in
            if let page = try? await AppModel.shared.api.drivePlace(path).page, let p = view.document?.page(at: page) { view.go(to: p) }
            placing = false
        }
        observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self, weak view] _ in
            MainActor.assumeIsolated {
                guard let self, !self.placing, let view, let page = view.currentPage, let i = view.document?.index(for: page) else { return }
                self.keep(path, page: i)
            }
        }
    }

    /** [page] kept a moment after it's turned to. */
    func keep(_ path: String, page: Int, tool: String? = nil) {
        keeping?.cancel()
        keeping = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            var change: [String: Any] = ["page": page]
            if let tool { change["tool"] = tool }
            try? await AppModel.shared.api.driveChangeState(path, change)
        }
    }

    deinit { observer.map(NotificationCenter.default.removeObserver) }
}

private struct QuickLookPreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) as URL? != url { view.previewItem = url as NSURL }
    }
}

/** The notes (and tasks, events) linking to the drive file at [path], under it; nothing if none. */
struct LinkedFrom: View {
    let path: String
    @State private var refs: [RefItem] = []
    @Environment(\.openURL) private var openURL

    var body: some View {
        if !refs.isEmpty {
            VStack(spacing: 0) {
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        Text("Linked from").font(.caption).foregroundStyle(.secondary)
                        ForEach(refs, id: \.url) { r in
                            Button(r.title) {
                                if let m = r.url.firstMatch(of: /\/files\/([^?#]+)$/) {
                                    NotificationCenter.default.post(name: .driveReveal, object: "Projects/" + m.output.1.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }.joined(separator: "/"))
                                } else if let u = URL(string: r.url) { openURL(u) }
                            }
                            .buttonStyle(.link).font(.caption)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }
            }
        }
        Color.clear.frame(height: 0).task(id: path) { refs = (try? await AppModel.shared.api.backlinks(AppModel.shared.api.filePage(path))) ?? [] }
    }
}
