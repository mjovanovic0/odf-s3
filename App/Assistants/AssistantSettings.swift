import S3Core
import SwiftUI

struct AssistantSettings: View {
    @Environment(AppModel.self) private var app
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Let AI assistants read my buckets", isOn: Binding(get: { app.assistants.isOn }, set: { isOn in app.changeAssistants { $0.isOn = isOn } }))
            Text("Assistants on this Mac can list and read objects in the buckets that you select. They cannot change or delete objects. They do not get your keys.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = app.assistantProblem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if app.assistants.isOn {
                DetailBox {
                    Label { Text("**Data can leave this Mac.** Most assistants send what they read to their AI provider. Each program on this Mac can read the selected buckets in this way.").fixedSize(horizontal: false, vertical: true) }
                        icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                buckets
                HStack {
                    Button("Copy command for Claude Code") { copy(Self.command, "Paste the command in Terminal.") }
                    Button("Copy settings for other apps") { copy(Self.settings, "Paste the text in the MCP settings of the app.") }
                    if let copied { Text(copied).font(.callout).foregroundStyle(.secondary) }
                }
            } else { Spacer() }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var buckets: some View {
        List {
            ForEach(app.groups, id: \.name) { group in
                Section(group.name) {
                    ForEach(group.connections) { connection in
                        if let bucket = connection.bucket {
                            BucketToggle(connection: connection, bucket: bucket, title: connection.name)
                        } else {
                            BucketChoices(connection: connection)
                        }
                    }
                }
            }
        }
        .listStyle(.inset).alternatingRowBackgrounds(.disabled).scrollContentBackground(.hidden)
        .overlay { if app.connections.isEmpty { Text("No connections yet").foregroundStyle(.secondary) } }
        .overlay { RoundedRectangle(cornerRadius: PF.smallRadius).strokeBorder(Color(nsColor: PF.border), lineWidth: 1).allowsHitTesting(false) }
        .clipShape(.rect(cornerRadius: PF.smallRadius))
    }

    private func copy(_ text: String, _ note: String) {
        Clipboard.copy(text)
        copied = note
    }

    private static var program: String { Bundle.main.executablePath ?? "" }
    private static var command: String { "claude mcp add --scope user odf-s3 -- \(RequestLogEntry.quoted(program)) --mcp" }
    private static var settings: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        struct Server: Encodable { var command: String, args = ["--mcp"] }
        return (try? encoder.encode(["mcpServers": ["odf-s3": Server(command: program)]])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

private struct BucketToggle: View {
    @Environment(AppModel.self) private var app
    let connection: S3Connection, bucket: String, title: String

    var body: some View {
        Toggle(isOn: Binding(get: { app.assistants.includes(bucket, of: connection) },
                             set: { isOn in app.changeAssistants { $0.set(bucket, of: connection, to: isOn) } })) {
            Text(title).lineLimit(1).truncationMode(.middle)
        }
        .toggleStyle(.checkbox)
    }
}

/// The buckets of a connection that opens all of them. The server is asked when the user opens the row.
private struct BucketChoices: View {
    @Environment(AppModel.self) private var app
    let connection: S3Connection
    @State private var isOpen = false
    @State private var found: [String]?
    @State private var problem: String?

    /// Also those the user opened by name, and selected ones that the server does not list now.
    private var names: [String] {
        Set((found ?? []) + (connection.openedBuckets ?? []) + app.assistants.selected(of: connection)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            ForEach(names, id: \.self) { BucketToggle(connection: connection, bucket: $0, title: $0) }
            if let problem { Text(problem).font(.callout).foregroundStyle(.secondary) }
            else if found == nil { ProgressView().controlSize(.small) }
            else if names.isEmpty { Text("This account has no buckets.").font(.callout).foregroundStyle(.secondary) }
        } label: {
            HStack {
                Text(connection.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                let count = app.assistants.selected(of: connection).count
                if found != nil { Text("\(count) of \(names.count) selected").foregroundStyle(.secondary) }
                else if count > 0 { Text("\(count) selected").foregroundStyle(.secondary) }
            }
        }
        .task(id: isOpen) {
            guard isOpen else { return }
            problem = nil
            do { found = try await app.service(connection).buckets().map(\.name) }
            catch is CancellationError {}
            catch { problem = Explanation.reason(error, connection: connection) + "." }
        }
    }
}
