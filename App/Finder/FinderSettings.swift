import S3Core
import SwiftUI

struct FinderSettings: View {
    @Environment(AppModel.self) private var app
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Files download when you open them. Copies stay on this Mac until macOS needs the space or you remove them.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Table(app.connections) {
                TableColumn("Connection") { Text($0.name).lineLimit(1).help($0.name) }
                TableColumn("From") { Text($0.cluster ?? "Added by hand").foregroundStyle(.secondary).lineLimit(1) }
                TableColumn("In Finder") { connection in
                    toggle("Show \(connection.name) in Finder", connection.isInFinder) {
                        // Showing it again starts without changes.
                        change(connection, shows: $0, allows: false)
                    }
                }
                .width(80)
                TableColumn("Allow changes") { connection in
                    toggle("Let Finder change \(connection.name)", connection.isWritableInFinder) { change(connection, shows: true, allows: $0) }
                        .disabled(!connection.isInFinder)
                }
                .width(100)
            }
            DetailBox {
                Label { Text("**Finder does not ask before it deletes.** A file that you delete in Finder is also gone from S3.").fixedSize(horizontal: false, vertical: true) }
                    icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            if let kept = app.finder.kept {
                HStack {
                    Text("Finder did not upload some files. The app kept them on this Mac.")
                    Spacer()
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([kept])
                        app.finder.dismissKept()
                    }
                }
            }
            if let problem = problem ?? app.finder.problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(20)
    }

    private func toggle(_ label: String, _ isOn: Bool, _ set: @escaping @MainActor @Sendable (Bool) -> Void) -> some View {
        Toggle(label, isOn: Binding(get: { isOn }, set: set)).toggleStyle(.checkbox).labelsHidden()
    }

    private func change(_ connection: S3Connection, shows: Bool, allows: Bool) {
        var changed = connection
        (changed.showsInFinder, changed.allowsFinderChanges) = (shows, allows)
        do { try app.save(changed); problem = nil } catch { problem = "The Keychain did not save this. \(error.localizedDescription)" }
    }
}
