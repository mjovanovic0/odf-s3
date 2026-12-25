import Observation
import S3Core
import SwiftUI

/// Whether old contents can come back.
enum Recovery {
    case checking, possible, impossible, unknown

    static func of(_ bucket: String, _ service: S3Service) async -> Recovery {
        // With "Suspended", a new object replaces the last one for good.
        do { return try await service.versioning(bucket: bucket) == "Enabled" ? .possible : .impossible } catch { return .unknown }
    }
}

private struct RecoveryNote: View {
    let recovery: Recovery
    let isDelete: Bool

    var body: some View {
        switch recovery {
        case .checking: ProgressView().controlSize(.small)
        case .possible:
            DetailBox { Text(isDelete ? "This bucket keeps old versions. An administrator can get deleted objects back." : "This bucket keeps old versions, so an administrator can get the old objects back.").fixedSize(horizontal: false, vertical: true) }
        case .impossible:
            warning(isDelete ? "This bucket does not keep old versions. You cannot get deleted objects back." : "This bucket does not keep old versions. You cannot get the old objects back.")
        case .unknown:
            warning("The server did not tell the app if this bucket keeps old versions. "
                + (isDelete ? "You possibly cannot get deleted objects back." : "You possibly cannot get the old objects back."))
        }
    }

    private func warning(_ text: String) -> some View {
        DetailBox { Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) } }
    }
}

/// Keys with their sizes. Short lists take only the room they need.
private struct KeyList: View {
    let rows: [(key: String, size: Int64)]

    var body: some View {
        List(rows.indices, id: \.self) { index in
            HStack {
                Text(rows[index].key).monospaced().lineLimit(1).truncationMode(.middle).help(rows[index].key)
                Spacer()
                Text(size(rows[index].size)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .listStyle(.bordered).frame(height: min(190, Double(rows.count) * 28 + 12))
    }
}

/// Title, contents and buttons, as in the other sheets. Escape always cancels.
private struct SheetLayout<Content: View, Buttons: View>: View {
    var title: String
    var width = 480.0
    var cancel: () -> Void
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3.weight(.semibold)).lineLimit(3).accessibilityAddTraits(.isHeader)
            content
            HStack {
                Spacer()
                buttons
            }
        }
        .padding(20).frame(width: width).onExitCommand(perform: cancel)
    }
}

// MARK: Overwrite

/// Asked before an upload replaces objects.
@MainActor @Observable
final class OverwriteQuestion {
    enum Answer { case cancel, onlyNew, replace }

    let target: BrowserModel.UploadTarget
    let conflicts: [(file: UploadItem, object: S3Object)]
    let total: Int
    private(set) var recovery = Recovery.checking
    @ObservationIgnored private var given: Answer?
    @ObservationIgnored private var waiting: CheckedContinuation<Answer, Never>?

    init(_ target: BrowserModel.UploadTarget, conflicts: [(UploadItem, S3Object)], total: Int) {
        (self.target, self.conflicts, self.total) = (target, conflicts.map { ($0.0, $0.1) }, total)
    }

    func answer() async -> Answer {
        if let given { return given }
        return await withCheckedContinuation { waiting = $0 }
    }

    /// Only the first answer counts.
    func give(_ answer: Answer) {
        guard given == nil else { return }
        given = answer
        waiting?.resume(returning: answer)
        waiting = nil
    }

    func check() async { recovery = await Recovery.of(target.bucket, target.service) }
}

struct OverwriteSheet: View {
    @Environment(\.dismiss) private var dismiss
    let question: OverwriteQuestion

    private var place: String { "\(question.target.bucket) on \(question.target.connection.cluster ?? question.target.connection.name)" }

    var body: some View {
        let count = question.conflicts.count, new = question.total - count
        SheetLayout(title: question.total == 1 ? "Replace \(question.conflicts[0].file.file.lastPathComponent)?" : "\(count.formatted()) of \(counted(question.total, "file")) already \(count == 1 ? "exists" : "exist")") {
            answer(.cancel)
        } content: {
            if question.total == 1 {
                let (file, object) = question.conflicts[0]
                Text("\(place) already has an object with this key.").foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow { Text("").accessibilityHidden(true); Text("Size"); Text("Modified") }.foregroundStyle(.secondary)
                    GridRow { Text("In the bucket"); Text(size(object.size)); Text(object.modified?.formatted(date: .abbreviated, time: .shortened) ?? "") }
                    GridRow { Text("Your file"); Text(size(file.size)); Text(file.modified?.formatted(date: .abbreviated, time: .shortened) ?? "") }
                }
                .monospacedDigit()
            } else {
                Text("In \(question.target.prefix.isEmpty ? place : "\(question.target.prefix) in \(place)").").foregroundStyle(.secondary)
                KeyList(rows: question.conflicts.map { ($0.object.key, $0.object.size) })
            }
            RecoveryNote(recovery: question.recovery, isDelete: false)
        } buttons: {
            Button("Cancel", role: .cancel) { answer(.cancel) }.keyboardShortcut(.defaultAction)
            if new > 0 { Button("Upload only the \(new == 1 ? "new file" : "\(new.formatted()) new files")") { answer(.onlyNew) } }
            Button(question.total == 1 ? "Replace" : "Replace \(counted(count, "object"))", role: .destructive) { answer(.replace) }
        }
        .task { await question.check() }
        // Also when the window closes, so that the upload doesn't wait for ever.
        .onDisappear { question.give(.cancel) }
    }

    private func answer(_ answer: OverwriteQuestion.Answer) {
        question.give(answer)
        dismiss()
    }
}

// MARK: Delete

/// Counts what a delete removes. Exactly the counted objects are deleted, also when others are added meanwhile.
@MainActor @Observable
final class DeleteQuestion {
    let chosen: ChosenRows
    private(set) var items: [Transfer.Item]
    private(set) var size: Int64
    private(set) var isCounting: Bool
    private(set) var problem: (any Error)?
    private(set) var recovery = Recovery.checking
    var typed = ""

    init(_ chosen: ChosenRows) {
        self.chosen = chosen
        items = chosen.objects.map { .init(key: $0.key, size: $0.size) }
        size = chosen.objects.reduce(0) { $0 + $1.size }
        isCounting = !chosen.folders.isEmpty
    }

    var isOneFolder: Bool { chosen.folders.count == 1 && chosen.objects.isEmpty }

    /// What the user must type before a large delete.
    var nameToType: String? {
        if isOneFolder, let name = chosen.folders[0].dropLast().split(separator: "/", omittingEmptySubsequences: false).last, !name.isEmpty { return String(name) }
        return chosen.folders.isEmpty && chosen.objects.count <= 100 ? nil : chosen.bucket
    }

    var isAllowed: Bool { !isCounting && problem == nil && !items.isEmpty && recovery != .checking && (nameToType == nil || typed == nameToType) }

    func check() async {
        async let recovery = Recovery.of(chosen.bucket, chosen.service)
        await count()
        self.recovery = await recovery
    }

    func count() async {
        guard !chosen.folders.isEmpty else { return }
        items = chosen.objects.map { .init(key: $0.key, size: $0.size) }
        size = chosen.objects.reduce(0) { $0 + $1.size }
        (isCounting, problem) = (true, nil)
        do {
            for folder in chosen.folders {
                try await chosen.service.listAll(bucket: chosen.bucket, prefix: folder) { page in
                    await MainActor.run {
                        self.items += page.map { .init(key: $0.key, size: $0.size) }
                        self.size += page.reduce(0) { $0 + $1.size }
                    }
                }
            }
        } catch { if !Task.isCancelled { problem = error } }
        isCounting = false
    }
}

struct DeleteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @Bindable var question: DeleteQuestion

    private var title: String {
        let chosen = question.chosen, objects = chosen.objects.count, folders = chosen.folders.count
        if question.isOneFolder { return "Delete the folder \(chosen.folders[0]) from \(chosen.bucket)?" }
        if folders == 0, objects == 1 { return "Delete \(chosen.objects[0].key.split(separator: "/").last.map(String.init) ?? chosen.objects[0].key) from \(chosen.bucket)?" }
        let what = [folders == 0 ? nil : counted(folders, "folder"), objects == 0 ? nil : counted(objects, "object")].compactMap { $0 }.joined(separator: " and ")
        return "Delete \(what) from \(chosen.bucket)?"
    }

    var body: some View {
        let chosen = question.chosen, server = chosen.connection.cluster ?? chosen.connection.name, count = counted(question.items.count, "object")
        SheetLayout(title: title) { dismiss() } content: {
            if question.isCounting {
                Text("The app counts the objects: \(question.items.count.formatted()) at this time.").foregroundStyle(.secondary).monospacedDigit()
                ProgressView().progressViewStyle(.linear)
            } else if let problem = question.problem {
                DetailBox { Text("The app did not count the objects. \(Explanation.reason(problem, connection: chosen.connection))") }
                Button("Try again") { Task { await question.count() } }
            } else if question.items.isEmpty {
                Text("There are no objects to delete.").foregroundStyle(.secondary)
            } else {
                if chosen.folders.isEmpty {
                    Text("On \(server), \(size(question.size)) in total.").foregroundStyle(.secondary)
                    KeyList(rows: question.items.map { ($0.key, $0.size) })
                } else {
                    Text("On \(server). \(question.isOneFolder ? "It holds" : "The selection holds") **\(count)**, \(size(question.size)) in total, including subfolders.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                RecoveryNote(recovery: question.recovery, isDelete: true)
                if let name = question.nameToType {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Type \(Text(name).bold().monospaced()) to confirm").textSelection(.enabled)
                        TextField("Name", text: $question.typed).textFieldStyle(.roundedBorder).monospaced().labelsHidden()
                    }
                }
            }
        } buttons: {
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.defaultAction)
            Button(question.isCounting || question.items.isEmpty ? "Delete" : "Delete \(count)", role: .destructive, action: confirm).disabled(!question.isAllowed)
        }
        .task { await question.check() }
    }

    private func confirm() {
        guard question.isAllowed else { return }
        app.transfers.delete(question.items, from: question.chosen)
        dismiss()
    }
}

// MARK: Tags

@MainActor @Observable
final class TagEditor {
    struct Tag: Identifiable { let id = UUID(); var key = "", value = "" }

    let location: ObjectLocation
    var tags: [Tag] = []
    private(set) var isBusy = true
    private(set) var isLoaded = false
    private(set) var problem: (any Error)?
    /// What the server has now, when that isn't what the user started from.
    private(set) var theirs: [String: String]?
    private var original: [String: String] = [:]
    private let app: AppModel

    init(_ location: ObjectLocation, app: AppModel) { (self.location, self.app) = (location, app) }

    /// A line without a key and a value doesn't count.
    private var filled: [(key: String, value: String)] { tags.filter { !$0.key.isEmpty || !$0.value.isEmpty }.map { ($0.key, $0.value) } }
    var count: Int { filled.count }
    var mistake: String? { S3Service.tagProblem(filled) }
    var mine: [String: String] { Dictionary(filled) { $1 } }
    var canSave: Bool { isLoaded && !isBusy && mistake == nil && mine != original }

    func load() async {
        await work {
            self.show(try await self.app.service(self.location.connection).tags(bucket: self.location.bucket, key: self.location.key))
        }
    }

    func show(_ found: [String: String]) {
        (original, theirs, isLoaded) = (found, nil, true)
        tags = found.sorted { $0.key < $1.key }.map { Tag(key: $0.key, value: $0.value) }
        if tags.isEmpty { tags = [Tag()] }
    }

    /// Takes the ID, not the row: a row reads `tags` again, and Swift stops the app when that happens during the removal.
    func remove(_ id: Tag.ID) { tags.removeAll { $0.id == id } }

    /// Returns true when the tags are saved. S3 replaces all tags at once, so changes of others are looked for first.
    func save(overTheirs: Bool = false) async -> Bool {
        guard mistake == nil else { return false }
        var isSaved = false
        await work {
            let service = try self.app.service(self.location.connection), bucket = self.location.bucket, key = self.location.key
            let now = try await service.tags(bucket: bucket, key: key)
            // After the user agreed to replace their tags, only newer changes ask again.
            guard now == (overTheirs ? self.theirs : self.original) else { return self.theirs = now }
            try await service.setTags(self.mine, bucket: bucket, key: key)
            self.app.tagChanges += 1
            isSaved = true
        }
        return isSaved
    }

    private func work(_ body: () async throws -> Void) async {
        (isBusy, problem) = (true, nil)
        do { try await body() } catch { if !Task.isCancelled { problem = error } }
        isBusy = false
    }
}

struct TagSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var editor: TagEditor

    var body: some View {
        if let theirs = editor.theirs { conflict(theirs) } else { form }
    }

    private var form: some View {
        SheetLayout(title: "Tags of \(editor.location.name)") { dismiss() } content: {
            Text("\(editor.location.key) in \(editor.location.bucket)").foregroundStyle(.secondary).lineLimit(2)
            if editor.isLoaded {
                Grid(alignment: .leading, horizontalSpacing: 9, verticalSpacing: 7) {
                    if !editor.tags.isEmpty { GridRow { Text("Key"); Text("Value"); Text("").accessibilityHidden(true) }.foregroundStyle(.secondary) }
                    ForEach($editor.tags) { $tag in
                        GridRow {
                            TextField("Key", text: $tag.key)
                            TextField("Value", text: $tag.value)
                            Button("Remove tag \(tag.key)", systemImage: "minus.circle") { editor.remove(tag.id) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                }
                .textFieldStyle(.roundedBorder).labelsHidden()
                HStack {
                    Button("Add tag") { editor.tags.append(.init()) }.disabled(editor.tags.count >= 10)
                    Text("\(editor.count) of 10 tags").foregroundStyle(.secondary).monospacedDigit()
                }
                Text("Tags have no encryption, so do not put secrets in them.").font(.callout).foregroundStyle(.secondary)
                if let mistake = editor.mistake { Label(mistake, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            } else if editor.problem == nil {
                ProgressView().controlSize(.small)
            }
            problem
        } buttons: {
            if editor.isBusy, editor.isLoaded { ProgressView().controlSize(.small) }
            Button("Cancel", role: .cancel) { dismiss() }
            Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(!editor.canSave)
        }
        .task { if !editor.isLoaded { await editor.load() } }
    }

    @ViewBuilder private var problem: some View {
        if let problem = editor.problem {
            DetailBox { Text(Explanation.reason(problem, connection: editor.location.connection)) }
            if !editor.isLoaded { Button("Try again") { Task { await editor.load() } } }
        }
    }

    private func conflict(_ theirs: [String: String]) -> some View {
        let mine = editor.mine, keys = Set(theirs.keys).union(mine.keys).filter { theirs[$0] != mine[$0] }.sorted()
        return SheetLayout(title: "Someone changed the tags") { dismiss() } content: {
            Text("If you save now, you replace their changes.").foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow { Text("Key"); Text("On the server"); Text("Yours") }.foregroundStyle(.secondary)
                ForEach(keys, id: \.self) { key in
                    GridRow {
                        Text(key)
                        ForEach([theirs[key], mine[key]], id: \.self) { Text($0 ?? "none").foregroundStyle($0 == nil ? .secondary : .primary) }
                    }
                }
            }
            problem
        } buttons: {
            Button("Load theirs") { editor.show(theirs) }.keyboardShortcut(.defaultAction)
            Button("Save mine", role: .destructive) { save(overTheirs: true) }.disabled(editor.isBusy)
        }
    }

    private func save(overTheirs: Bool = false) {
        Task { if await editor.save(overTheirs: overTheirs) { dismiss() } }
    }
}

// MARK: Failures and drop area

struct FailuresSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    let transfer: Transfer

    private var summary: String {
        switch transfer.action {
        case .upload: "To \(transfer.place). The app uploaded \(transfer.done.formatted()) of \(transfer.total.formatted())."
        case .delete: "From \(transfer.place). The app deleted \(transfer.done.formatted()) of \(transfer.total.formatted())."
        case .download: "From \(transfer.place). The app downloaded \(transfer.done.formatted()) of \(transfer.total.formatted())."
        case .copy: "To \(transfer.place). The app copied \(transfer.done.formatted()) of \(transfer.total.formatted())."
        case .restore: "In \(transfer.place). The app restored \(transfer.done.formatted()) of \(transfer.total.formatted())."
        }
    }

    var body: some View {
        SheetLayout(title: transfer.title, width: 720) { dismiss() } content: {
            Text(summary).foregroundStyle(.secondary)
            Table(transfer.failures) {
                TableColumn("Key") { Text($0.item.key).monospaced().truncationMode(.middle).help($0.item.key) }.width(ideal: 260)
                TableColumn("Reason") { failure in
                    let reason = Explanation.reason(failure.error, connection: transfer.connection)
                    Text(reason).help(reason)
                }.width(ideal: 400)
            }
            .frame(height: 220)
        } buttons: {
            Button("Copy list") {
                Clipboard.copy(transfer.failures.map { "\($0.item.key)\t\(Explanation.reason($0.error, connection: transfer.connection))" }.joined(separator: "\n"))
            }
            if !transfer.retryable.isEmpty {
                Button("Retry failed items") {
                    dismiss()
                    app.transfers.retry(transfer)
                }
            }
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
    }
}

/// Shown while files are dragged over the window.
struct DropArea: View {
    let prefix: String, bucket: String
    let connection: S3Connection?

    var body: some View {
        let server = connection.map { " on \($0.cluster ?? $0.name)" } ?? ""
        VStack(spacing: 4) {
            Text("Upload to \(prefix.isEmpty ? bucket : prefix)").font(.title3.weight(.semibold))
            Text(prefix.isEmpty ? String(server.dropFirst()) : "in \(bucket)\(server)").foregroundStyle(.secondary)
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3) }
        .padding(10).allowsHitTesting(false)
    }
}
