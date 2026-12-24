import KubeCore
import S3Core
import SwiftUI

struct ClusterSettings: View {
    @Environment(AppModel.self) private var app
    @State private var isAdding = false
    @State private var isAddingConnection = false
    @State private var isRemoving = false
    @State private var problem: String?

    private var selected: SavedCluster? { app.cluster(app.editedCluster) }

    var body: some View {
        @Bindable var app = app
        HStack(spacing: 12) {
            VStack(spacing: 0) {
                List(app.clusters, selection: $app.editedCluster) { cluster in
                    let count = app.connections(of: cluster).count
                    VStack(alignment: .leading, spacing: 1) {
                        Text(cluster.name).lineLimit(1)
                        Text("\(count) \(count == 1 ? "connection" : "connections")").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Divider()
                HStack(spacing: 14) {
                    Button("Add", systemImage: "plus") { isAdding = true }.help("Add OpenShift cluster")
                    Button("Remove", systemImage: "minus") { isRemoving = true }.disabled(selected == nil).help("Remove this cluster")
                    Spacer()
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).padding(10)
            }
            .frame(width: 220).glassCard()
            if let selected {
                ClusterEditor(cluster: selected).id(selected.id).glassCard()
            } else {
                Text(app.clusters.isEmpty ? "No clusters yet" : "Choose a cluster").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity).glassCard()
            }
        }
        .padding(16)
        .onAppear(perform: selectFirst)
        .onChange(of: app.clusters.map(\.id)) { selectFirst() }
        .sheet(isPresented: $isAdding) {
            AddClusterSheet(app: app, newConnection: {
                isAdding = false
                isAddingConnection = true
            }) { _ in }
        }
        .sheet(isPresented: $isAddingConnection) { ConnectionSheet { _ in } }
        .confirmationDialog("Remove \(selected?.name ?? "")?", isPresented: $isRemoving, presenting: selected) { cluster in
            let count = app.connections(of: cluster).count
            if count > 0 {
                Button("Keep \(count == 1 ? "its connection" : "its \(count) connections")") { remove(cluster, keeping: true) }
                Button("Remove the \(count == 1 ? "connection" : "connections") too", role: .destructive) { remove(cluster, keeping: false) }
            } else {
                Button("Remove", role: .destructive) { remove(cluster, keeping: true) }
            }
        } message: { _ in
            Text("Nothing changes on the cluster or in the kubeconfig. Connections that you keep continue to work, but the app cannot refresh their keys.")
        }
        .alert("The Keychain did not remove a connection", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {} message: { Text(problem ?? "") }
    }

    private func selectFirst() { if selected == nil { app.editedCluster = app.clusters.first?.id } }

    private func remove(_ cluster: SavedCluster, keeping: Bool) {
        do { try app.remove(cluster, keepingConnections: keeping) } catch { problem = error.localizedDescription }
    }
}

private struct ClusterEditor: View {
    @Environment(AppModel.self) private var app
    let cluster: SavedCluster
    @State private var name: String
    @State private var isSearching = false
    @State private var problem: String?

    init(cluster: SavedCluster) {
        self.cluster = cluster
        _name = State(initialValue: cluster.name)
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Name", text: $name).onSubmit(rename)
                if cleanName != cluster.name, !app.isNameFree(cleanName, for: cluster.id) { Text("Choose a name no other cluster has.").foregroundStyle(.orange) }
                LabeledContent("Kubeconfig") {
                    VStack(alignment: .trailing) {
                        Text(cluster.shownPath).monospaced().textSelection(.enabled)
                        Button("Choose another file") { KubeconfigPanel.choose(change) }
                    }
                }
                LabeledContent("Context", value: "\(cluster.context), as \(cluster.user)")
                LabeledContent("API server") { Text(cluster.server).monospaced().textSelection(.enabled) }
                LabeledContent("Last searched", value: searched)
                if !cluster.acceptedCertificates.isEmpty {
                    LabeledContent("Certificate") {
                        VStack(alignment: .trailing) {
                            Text("Accepted by you")
                            Button("Stop trusting") {
                                ClusterSession.forgetCertificates(of: cluster)
                                var changed = cluster
                                changed.acceptedCertificates = [:]
                                app.save(changed)
                            }
                        }
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Save", action: rename).keyboardShortcut("s").disabled(cleanName == cluster.name || !app.isNameFree(cleanName, for: cluster.id))
                Button("Find buckets") { isSearching = true }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .onChange(of: cluster.name) { name = cluster.name }
        .sheet(isPresented: $isSearching) { FindBucketsSheet(cluster: cluster, app: app) }
    }

    private var searched: String {
        guard let date = cluster.lastSearched else { return "Never" }
        return date.formatted(date: .abbreviated, time: .shortened) + (cluster.foundCount.map { ". \(app.connections(of: cluster).count) of \($0) added." } ?? "")
    }

    private func rename() {
        do { try app.rename(cluster, to: cleanName); problem = nil } catch { problem = "The Keychain did not save the new name. \(error.localizedDescription)" }
    }

    private func change(to path: String) {
        do { app.save(try cluster.moved(to: path)); problem = nil } catch { problem = error.localizedDescription }
    }
}
