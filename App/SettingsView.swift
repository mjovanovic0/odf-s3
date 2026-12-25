import S3Core
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        TabView(selection: $app.settingsTab) {
            Tab("General", systemImage: "switch.2", value: AppModel.SettingsTab.general) { GeneralSettings().patternFly().glassCard().padding(16).background(Felt()) }
            Tab("Connections", systemImage: "link", value: AppModel.SettingsTab.connections) { ConnectionSettings().patternFly().background(Felt()) }
            Tab("Clusters", systemImage: "cube", value: AppModel.SettingsTab.clusters) { ClusterSettings().patternFly().background(Felt()) }
            Tab("Finder", systemImage: "folder", value: AppModel.SettingsTab.finder) { FinderSettings().patternFly().glassCard().padding(16).background(Felt()) }
            Tab("Assistants", systemImage: "sparkles", value: AppModel.SettingsTab.assistants) { AssistantSettings().patternFly().glassCard().padding(16).background(Felt()) }
        }
        .scrollContentBackground(.hidden)
        .frame(width: 780, height: 520)
        .feltWindow()
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .font(.body).tint(Color(nsColor: PF.brand))
    }
}

struct GeneralSettings: View {
    @AppStorage(Preference.opensInspector) private var opensInspector = false
    @AppStorage(Preference.opensLog) private var opensLog = false
    @AppStorage(Preference.previewLimit) private var previewLimit = 20

    var body: some View {
        Form {
            Section("When a window opens") {
                Toggle("Show the inspector", isOn: $opensInspector)
                Toggle("Show the request log", isOn: $opensLog)
            }
            Section("Previews") {
                LabeledContent("Ask before downloading more than") {
                    HStack {
                        TextField("Megabytes", value: $previewLimit, format: .number).labelsHidden().multilineTextAlignment(.trailing).frame(width: 60)
                        Text("MB")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: previewLimit) { previewLimit = min(max(previewLimit, 1), 10_000) }
    }
}

struct ConnectionSettings: View {
    @Environment(AppModel.self) private var app
    @State private var isAdding = false
    @State private var isRemoving = false
    @State private var problem: String?

    var body: some View {
        @Bindable var app = app
        HStack(spacing: 12) {
            VStack(spacing: 0) {
                List(app.connections, selection: $app.editedConnection) { connection in
                    HStack(spacing: 8) {
                        ResourceBadge(isBucket: connection.bucket != nil, size: 9)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(connection.name).lineLimit(1).truncationMode(.middle)
                            Text(connection.cluster ?? "Added by hand").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                Divider()
                HStack(spacing: 14) {
                    Button("Add", systemImage: "plus") { isAdding = true }.help("New S3 connection")
                    Button("Remove", systemImage: "minus") { isRemoving = true }.disabled(selected == nil).help("Remove this connection")
                    Spacer()
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).padding(10)
            }
            .frame(width: 220).glassCard()
            if let selected {
                ConnectionEditor(connection: selected).id(selected.id).glassCard()
            } else {
                Text(app.connections.isEmpty ? "No connections yet" : "Choose a connection").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).glassCard()
            }
        }
        .padding(16)
        .onAppear { if selected == nil { app.editedConnection = app.connections.first?.id } }
        .sheet(isPresented: $isAdding) { ConnectionSheet { app.editedConnection = $0 } }
        .confirmationDialog("Remove \(selected?.name ?? "")?", isPresented: $isRemoving, presenting: selected) { connection in
            Button("Remove", role: .destructive) {
                do { try app.remove(connection) } catch { problem = error.localizedDescription }
                app.editedConnection = app.connections.first?.id
            }
        } message: { _ in Text("Its keys are deleted from this Mac’s Keychain. Nothing changes on the server.") }
        .alert("The Keychain did not remove the connection", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {} message: { Text(problem ?? "") }
    }

    private var selected: S3Connection? { app.connection(app.editedConnection) }
}

private struct ConnectionEditor: View {
    @Environment(AppModel.self) private var app
    let connection: S3Connection
    @State private var draft: ConnectionDraft
    @State private var test = ConnectionTest()
    @State private var problem: String?
    @State private var isRefreshing = false

    init(connection: S3Connection) {
        self.connection = connection
        _draft = State(initialValue: ConnectionDraft(connection))
    }

    private var changed: S3Connection? { draft.connection(changing: connection) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Name", text: $draft.name)
                TextField("Endpoint", text: $draft.endpoint)
                if let note = draft.endpointProblem { Text(note).foregroundStyle(.orange) }
                TextField("Access key", text: $draft.accessKey)
                SecureField("Secret key", text: $draft.secretKey)
                if let cluster = app.source(of: connection) {
                    LabeledContent("") { Button("Refresh keys from \(cluster.name)") { isRefreshing = true } }
                }
                TextField("Region", text: $draft.region)
                TextField("Bucket", text: $draft.bucket, prompt: Text("All buckets"))
                Picker("Addressing", selection: $draft.usesPathStyle) {
                    Text("Path-style").tag(true)
                    Text("Virtual-hosted").tag(false)
                }
                LabeledContent("Certificate") { certificate }
                TestResult(test: test)
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Test connection", action: runTest).disabled(changed == nil || test.isRunning)
                Button("Save") { attempt { if let changed { try app.save(changed) } } }
                    .buttonStyle(PFButtonStyle(isPrimary: true)).keyboardShortcut("s").disabled(changed == nil || changed == connection)
            }
            .padding(12)
        }
        .onChange(of: draft) { test.reset() }
        .onChange(of: connection) { old, new in
            // After saving, or a change made in the main window. Accepting a certificate keeps unsaved edits.
            if ConnectionDraft(old) != ConnectionDraft(new) { draft = ConnectionDraft(new) }
        }
        .onDisappear { test.reset() }
        .sheet(isPresented: $isRefreshing) {
            if let cluster = app.source(of: connection) { RefreshKeysSheet(connection: connection, cluster: cluster, app: app) }
        }
        .certificateSheet(test, accepted: app.certificates(connection)) {
            attempt {
                // A test must not save the rest of the draft, only what was just accepted.
                var saved = connection
                saved.acceptedCertificates = app.certificates(connection).saved
                if saved != connection { try app.save(saved) }
            }
            runTest()
        }
    }

    @ViewBuilder private var certificate: some View {
        if !connection.usesTLS {
            Text("None, this connection is not encrypted")
        } else {
            switch app.certificateState(connection) {
            case .trusted: Text("Trusted by macOS")
            case .accepted(let fingerprint):
                VStack(alignment: .trailing) {
                    Text("Accepted by you")
                    Text(fingerprint).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).multilineTextAlignment(.trailing)
                    Button("Stop trusting") { attempt { try app.withdrawCertificate(connection) } }
                }
            case nil: Text("Not checked yet").foregroundStyle(.secondary)
            }
        }
    }

    private func runTest() {
        if let changed { test.run(changed, accepted: app.certificates(connection), log: app.logger) }
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work(); problem = nil } catch { problem = "The Keychain did not save this. \(error.localizedDescription)" }
    }
}
