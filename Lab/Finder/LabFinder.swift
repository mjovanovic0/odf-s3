import Foundation
import Observation
import S3Core
import SwiftUI

/// The Lab leaves Finder to the app. Its own copy of this class would remove the location of the app.
@MainActor @Observable
final class FinderLocations {
    let problem: String? = nil, kept: URL? = nil

    init() {
        // Runs before `AppModel` reads the clusters. The Lab sees those of the app, and saves its changes for itself only.
        if let clusters = UserDefaults(suiteName: "net.jovanovich.odf-s3")?.data(forKey: "clusters") { UserDefaults.standard.register(defaults: ["clusters": clusters]) }
    }

    func update(_ connections: [S3Connection]) {}
    func finish() async {}
}

struct FinderSettings: View {
    var body: some View {
        Text("The Lab does not change Finder. Use the settings of ODF S3.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension FileManager {
    /// Its own folder for previews. The app and the Lab each empty theirs, and both can be open.
    var temporaryDirectory: URL { URL(filePath: NSTemporaryDirectory()).appending(path: "net.jovanovich.odf-s3-lab") }
}
