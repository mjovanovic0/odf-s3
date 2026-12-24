import KubeCore
import Observation
import S3Core
import SwiftUI

/// The steps of adding clusters: a kubeconfig, its contexts, then what each cluster offers.
@MainActor @Observable
final class AddClusterModel {
    var path = "" { didSet { if path != oldValue { read() } } }
    private(set) var choices: [Kubeconfig.ClusterChoice] = []
    private(set) var problem: ClusterExplanation?
    var chosen: Set<String> = []
    private(set) var searches: [ClusterSearch] = []
    private(set) var current = 0
    private(set) var firstAdded: S3Connection.ID?
    @ObservationIgnored let app: AppModel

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

    func read() {
        choices = []
        chosen = []
        problem = nil
        do {
            choices = try Kubeconfig(contentsOf: URL(filePath: fullPath)).clusterChoices
            let new = choices.filter { !app.isAdded($0) }
            if new.count == 1 { chosen = [new[0].context] }
        } catch let failure as Kubeconfig.Failure { problem = ClusterExplanation(failure, path: fullPath) } catch {}
    }

    func connect() {
        var names: Set<String> = []
        searches = choices.filter { chosen.contains($0.context) && !app.isAdded($0) }.map { choice in
            var name = app.freeName(choice)
            if !names.insert(name).inserted {
                name += ", \(choice.user)"
                names.insert(name)
            }
            return ClusterSearch(SavedCluster(name: name, kubeconfig: fullPath, context: choice.context, server: choice.server, user: choice.user), app: app)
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
        read()
    }

    func stop() { searches.forEach { $0.session.stop() } }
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
                Text("Choose a kubeconfig, then the contexts to use. The app reads this file and never changes it.").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Kubeconfig").fontWeight(.medium)
                HStack {
                    TextField("Kubeconfig", text: $model.path).labelsHidden().textFieldStyle(.roundedBorder).monospaced()
                    Button("Choose file") { KubeconfigPanel.choose { model.path = ($0 as NSString).abbreviatingWithTildeInPath } }
                }
            }
            if let problem = model.problem {
                StateView(title: problem.title, text: problem.text, detail: problem.detail) { Button("Reload kubeconfig") { model.read() } }
            } else if model.choices.isEmpty {
                StateView(title: "This kubeconfig has no contexts", text: "Log in with oc login first, or choose another file.") { Button("Reload kubeconfig") { model.read() } }
            } else {
                Table(model.choices) {
                    TableColumn("Context") { choice in
                        Toggle(isOn: Binding(get: { model.chosen.contains(choice.context) }, set: { if $0 { model.chosen.insert(choice.context) } else { model.chosen.remove(choice.context) } })) {
                            Text(choice.context).lineLimit(1).truncationMode(.middle)
                        }
                        .toggleStyle(.checkbox).disabled(model.app.isAdded(choice)).help(choice.context)
                    }
                    .width(min: 140, ideal: 200)
                    TableColumn("API server") { Text($0.server).monospaced().foregroundStyle(model.app.isAdded($0) ? .secondary : .primary).help($0.server) }.width(min: 180, ideal: 310)
                    TableColumn("User") { Text(model.app.isAdded($0) ? "Already added" : $0.user).foregroundStyle(model.app.isAdded($0) ? .secondary : .primary) }.width(min: 80, ideal: 120)
                }
                Text("Next, the app looks for S3 connections on each cluster you selected.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(model.chosen.count > 1 ? "Connect \(model.chosen.count) clusters" : "Connect cluster") { model.connect() }
                    .keyboardShortcut(.defaultAction).disabled(model.chosen.isEmpty)
            }
        }
        .padding(24)
    }
}

@MainActor enum KubeconfigPanel {
    static func choose(_ done: @escaping @MainActor (String) -> Void) {
        let panel = NSOpenPanel()
        panel.message = "Choose a kubeconfig file."
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".kube")
        panel.begin { if $0 == .OK, let url = panel.url { done(url.path) } }
    }
}
