import KubeCore
import Observation
import S3Core
import SwiftUI

/// The steps of adding clusters: a kubeconfig, its contexts, then what each cluster offers.
@MainActor @Observable
final class AddClusterModel {
    /// A kubeconfig, or a folder to look for them in.
    var path = "" { didSet { if path != oldValue { read() } } }
    private(set) var choices: [KubeconfigSearch.Found] = []
    private(set) var problem: ClusterExplanation?
    var chosen: Set<KubeconfigSearch.Found.ID> = []
    /// The folder `path` names, if it is one.
    private(set) var folder: String?
    private(set) var isSearching = false
    private(set) var progress = KubeconfigSearch.Progress()
    /// Nil until the folder has been searched.
    private(set) var result: KubeconfigSearch.Result?
    private(set) var searches: [ClusterSearch] = []
    private(set) var current = 0
    private(set) var firstAdded: S3Connection.ID?
    @ObservationIgnored let app: AppModel
    @ObservationIgnored private var task: Task<Void, Never>?

    init(app: AppModel) {
        self.app = app
        #if DEBUG
        path = DemoScript.kubeconfig ?? "~/.kube/config"
        #else
        path = "~/.kube/config"
        #endif
        read()
    }

    private var fullPath: String { (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath }

    /// Reads a file at once. A folder waits for `searchFolder`, or typing a path would search every folder on the way.
    func read() {
        task?.cancel()
        isSearching = false
        result = nil
        choices = []
        chosen = []
        problem = nil
        var isFolder: ObjCBool = false
        folder = FileManager.default.fileExists(atPath: fullPath, isDirectory: &isFolder) && isFolder.boolValue ? KubeconfigSearch.realPath(fullPath) : nil
        guard folder == nil else { return }
        do {
            let file = fullPath
            show(try Kubeconfig(contentsOf: URL(filePath: file)).clusterChoices.map { KubeconfigSearch.Found(path: file, choice: $0) })
        } catch let failure as Kubeconfig.Failure { problem = ClusterExplanation(failure, path: fullPath) } catch {}
    }

    /// From the panel, where choosing a folder is already the decision to search it.
    func pick(_ path: String) {
        self.path = (path as NSString).abbreviatingWithTildeInPath
        searchFolder()
    }

    func searchFolder() {
        guard let folder else { return }
        task?.cancel()
        isSearching = true
        progress = .init()
        task = Task {
            let result = try? await KubeconfigSearch.run(in: URL(filePath: folder)) { [self] progress in
                Task { @MainActor in if self.folder == folder { self.progress = progress } }
            }
            guard !Task.isCancelled, let result else { return }
            self.result = result
            isSearching = false
            show(result.found)
        }
    }

    private func show(_ found: [KubeconfigSearch.Found]) {
        choices = found
        let new = choices.filter { !app.isAdded($0.choice) }
        if new.count == 1 { chosen = [new[0].id] }
    }

    #if DEBUG
    func choose(_ contexts: [String]) { chosen = Set(choices.filter { contexts.contains($0.choice.context) }.map(\.id)) }
    #endif

    /// Where a file is, seen from the chosen folder.
    func shownPath(_ found: KubeconfigSearch.Found) -> String {
        guard let folder, found.path.hasPrefix(folder + "/") else { return (found.path as NSString).abbreviatingWithTildeInPath }
        return String(found.path.dropFirst(folder.count + 1))
    }

    func connect() {
        var names: Set<String> = []
        searches = choices.filter { chosen.contains($0.id) && !app.isAdded($0.choice) }.map { found in
            let choice = found.choice
            let base = app.freeName(choice)
            // Many kubeconfigs call their context "admin", so the user name alone may not tell them apart.
            let options = [base, "\(base), \(choice.user)"] + (2...).lazy.prefix(1000).map { "\(base) \($0)" }
            let name = options.first { !names.contains($0) && app.isNameFree($0, for: "") } ?? found.id
            names.insert(name)
            return ClusterSearch(SavedCluster(name: name, kubeconfig: found.path, context: choice.context, server: choice.server, user: choice.user), app: app)
        }
        current = 0
        // All at once, so the second cluster is usually ready when the first is done.
        searches.forEach { $0.start() }
    }

    var search: ClusterSearch? { searches.indices.contains(current) ? searches[current] : nil }

    /// Returns false after the last cluster.
    func next(added: S3Connection.ID? = nil) -> Bool {
        firstAdded = firstAdded ?? added
        search?.session.stop()
        current += 1
        return search != nil
    }

    func back() {
        stop()
        searches = []
        let wasSearched = result != nil
        read()
        if wasSearched { searchFolder() }
    }

    func stop() {
        task?.cancel()
        searches.forEach { $0.session.stop() }
    }
}

struct AddClusterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: AddClusterModel
    let newConnection: () -> Void
    let added: (S3Connection.ID) -> Void

    init(app: AppModel, newConnection: @escaping () -> Void, added: @escaping (S3Connection.ID) -> Void) {
        _model = State(initialValue: AddClusterModel(app: app))
        self.newConnection = newConnection
        self.added = added
    }

    var body: some View {
        VStack(spacing: 0) {
            if let search = model.search {
                ClusterSearchView(search: search, position: model.searches.count > 1 ? "\(model.current + 1) of \(model.searches.count)" : nil,
                                  cancel: model.searches.count > 1 ? { next() } : { dismiss() }, chooseFile: { model.back() }, newConnection: newConnection, anotherCluster: { model.back() })
                    .id(search.id).frame(maxHeight: .infinity)
                SearchButtons(search: search, skip: model.current + 1 < model.searches.count ? { next() } : nil, cancel: { finish() }) { next(added: $0) }
                    .id(search.id)
            } else {
                picker
            }
        }
        .frame(width: 720, height: 600)
        .onDisappear { model.stop() }
        #if DEBUG
        .onAppear { DemoScript.adding = model }
        #endif
    }

    private func next(added: S3Connection.ID? = nil) { if !model.next(added: added) { finish() } }

    private func finish() {
        dismiss()
        if let first = model.firstAdded { added(first) }
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Add OpenShift clusters").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("Choose a kubeconfig, or a folder to look for them in, then the contexts to use. The app only reads these files.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Kubeconfig or folder").fontWeight(.medium)
                HStack {
                    TextField("Kubeconfig or folder", text: $model.path).labelsHidden().textFieldStyle(.roundedBorder).monospaced().onSubmit { model.searchFolder() }
                    Button("Choose") { KubeconfigPanel.choose(orFolder: true) { model.pick($0) } }
                }
            }
            choices
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(model.chosen.count > 1 ? "Connect \(model.chosen.count) clusters" : "Connect cluster") { model.connect() }
                    .keyboardShortcut(.defaultAction).disabled(model.chosen.isEmpty)
            }
        }
        .padding(24)
    }

    @ViewBuilder private var choices: some View {
        if model.isSearching {
            VStack(spacing: 10) {
                ProgressView()
                Text("Looking for kubeconfigs. ^[\(model.progress.checked) file](inflect: true) checked, \(model.progress.kubeconfigs) found.")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.folder != nil, model.result == nil {
            StateView(title: "This is a folder", text: "The app can look for kubeconfigs in it and its subfolders. It recognizes them by their contents, so their names do not matter.") {
                Button("Search folder") { model.searchFolder() }
            }
        } else if let problem = model.problem {
            StateView(title: problem.title, text: problem.text, detail: problem.detail) { Button("Reload kubeconfig") { model.read() } }
        } else if model.choices.isEmpty, let result = model.result {
            StateView(title: "No kubeconfigs in this folder", text: "The app looked in its subfolders too. Files checked: \(result.progress.checked.formatted()). Choose another folder or a file.") {
                Button("Search again") { model.searchFolder() }
            }
        } else if model.choices.isEmpty {
            StateView(title: "This kubeconfig has no contexts", text: "Log in with oc login first, or choose another file.") { Button("Reload kubeconfig") { model.read() } }
        } else {
            table
            VStack(alignment: .leading, spacing: 4) {
                if let count = model.result?.duplicates, count > 0 {
                    Text("\(count == 1 ? "1 older copy of the same login is" : "\(count) older copies of the same logins are") not shown.")
                }
                Text("Next, the app looks for S3 connections on each cluster you selected.")
            }
            .foregroundStyle(.secondary)
        }
    }

    private var table: some View {
        Table(model.choices) {
            TableColumn("Context") { found in
                Toggle(isOn: Binding(get: { model.chosen.contains(found.id) }, set: { if $0 { model.chosen.insert(found.id) } else { model.chosen.remove(found.id) } })) {
                    Text(found.choice.context).lineLimit(1).truncationMode(.middle)
                }
                .toggleStyle(.checkbox).disabled(model.app.isAdded(found.choice)).help(found.choice.context)
            }
            .width(min: 100, ideal: model.folder == nil ? 200 : 105)
            TableColumn("API server") { Text($0.choice.server).monospaced().lineLimit(1).foregroundStyle(model.app.isAdded($0.choice) ? .secondary : .primary).help($0.choice.server) }
                .width(min: 150, ideal: model.folder == nil ? 310 : 285)
            TableColumn("User") { Text(model.app.isAdded($0.choice) ? "Already added" : $0.choice.user).foregroundStyle(model.app.isAdded($0.choice) ? .secondary : .primary) }
                .width(min: 80, ideal: 95)
            if model.folder != nil {
                TableColumn("File") { Text(model.shownPath($0)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help($0.path) }.width(min: 90, ideal: 130)
            }
        }
    }
}

@MainActor enum KubeconfigPanel {
    static func choose(orFolder: Bool = false, _ done: @escaping @MainActor (String) -> Void) {
        let panel = NSOpenPanel()
        panel.message = orFolder ? "Choose a kubeconfig file, or a folder to look for them in." : "Choose a kubeconfig file."
        panel.canChooseDirectories = orFolder
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".kube")
        panel.begin { if $0 == .OK, let url = panel.url { done(url.path) } }
    }
}
