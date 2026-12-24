import AppKit
import SwiftUI

struct FinderSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Preference.showsInFinder) private var isShown = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Show my buckets in Finder", isOn: $isShown).onChange(of: isShown) { app.updateFinder() }
            Text("ODF S3 is in the Finder sidebar, under Locations. Each cluster is a folder there, with its buckets in it.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Files download when you open them. Copies stay on this Mac until macOS needs the space or you remove them.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DetailBox {
                Label { Text("**Changes in Finder also change S3.** Finder asks before it deletes. It does not ask before a move or a new name.").fixedSize(horizontal: false, vertical: true) }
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
            if let problem = app.finder.problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
