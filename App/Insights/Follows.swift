import FinderCore
import InsightCore
import Observation
import S3Core
import SwiftUI
import UserNotifications

/// A folder that the app looks at again and again while it is open.
@MainActor @Observable
final class Follow: Identifiable {
    let connection: S3Connection, bucket: String, prefix: String
    /// The keys and folders that appeared or changed since the start.
    fileprivate(set) var new: Set<String> = []
    fileprivate(set) var problem: (any Error)?
    @ObservationIgnored fileprivate var task: Task<Void, Never>?

    init(_ target: BrowserModel.UploadTarget, prefix: String) { (connection, bucket, self.prefix) = (target.connection, target.bucket, prefix) }

    var name: String { prefix.isEmpty ? bucket : prefix }
}

@MainActor @Observable
final class Follows {
    private(set) var items: [Follow] = []
    /// The folder whose rows must load again.
    private(set) var lastChange: Transfers.Change?
    @ObservationIgnored var interval = Duration.seconds(30)
    /// Off for made-up data, which must not ask for a permission.
    @ObservationIgnored var notifies = true

    func item(_ connection: S3Connection.ID?, _ bucket: String?, _ prefix: String) -> Follow? {
        items.first { $0.connection.id == connection && $0.bucket == bucket && $0.prefix == prefix }
    }

    func start(_ target: BrowserModel.UploadTarget, prefix: String, app: AppModel) {
        guard item(target.connection.id, target.bucket, prefix) == nil else { return }
        let follow = Follow(target, prefix: prefix)
        items.append(follow)
        if notifies { Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) } }
        follow.task = Task { [weak self, weak app] in
            var watch = FolderWatch()
            while !Task.isCancelled {
                // The connection can have new keys by now.
                guard let self, let app, let connection = app.connection(follow.connection.id) else { return }
                do {
                    let (folders, objects) = try await FolderWatch.contents(app.service(connection), bucket: follow.bucket, prefix: follow.prefix)
                    if Task.isCancelled { return }
                    follow.problem = nil
                    let new = watch.look(folders: folders, objects: objects)
                    if !new.isEmpty {
                        follow.new.formUnion(new)
                        self.changed(follow)
                        self.notify(follow, new, objects)
                    }
                } catch {
                    if Task.isCancelled { return }
                    follow.problem = error
                    // Waiting does not make the folder smaller.
                    if error is FolderWatch.TooLarge { return }
                }
                try? await Task.sleep(for: self.interval)
            }
        }
    }

    func stop(_ follow: Follow) {
        follow.task?.cancel()
        items.removeAll { $0 === follow }
        if !follow.new.isEmpty { changed(follow) }
    }

    func forget(_ connection: S3Connection.ID) { items.filter { $0.connection.id == connection }.forEach(stop) }

    private func changed(_ follow: Follow) { lastChange = .init(connectionID: follow.connection.id, bucket: follow.bucket, prefix: follow.prefix) }

    private func notify(_ follow: Follow, _ new: [String], _ objects: [S3Object]) {
        guard notifies else { return }
        let content = UNMutableNotificationContent()
        content.title = "New in \(follow.name)"
        if new.count == 1 {
            let length = objects.first { $0.key == new[0] }.map { ", " + size($0.size) } ?? ""
            content.body = String(new[0].dropFirst(follow.prefix.count)) + length
        } else { content.body = counted(new.count, "new item") }
        content.sound = .default
        content.threadIdentifier = follow.bucket + "/" + follow.prefix
        content.userInfo = ["link": AppLink.place(connection: follow.connection.id, bucket: follow.bucket, key: new.count == 1 ? new[0] : follow.prefix).url.absoluteString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// Shows notifications also while the app is in front, and opens the folder after a click.
final class NotificationHandler: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = NotificationHandler()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound, .list] }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let link = (response.notification.request.content.userInfo["link"] as? String).flatMap(URL.init) else { return }
        _ = await MainActor.run { NSWorkspace.shared.open(link) }
    }
}

/// Beside the name of a folder that the app follows.
struct FollowLabel: View {
    @Environment(AppModel.self) private var app
    let follow: Follow

    var body: some View {
        HStack(spacing: 8) {
            if let problem = follow.problem {
                PFLabel(text: problem is FolderWatch.TooLarge ? "Too large to follow" : "Cannot look", symbol: "exclamationmark.triangle", color: Color(nsColor: PF.warning))
                    .help(problem is FolderWatch.TooLarge ? "The app follows folders with at most \(FolderWatch.limit.formatted()) objects." : Explanation.reason(problem, connection: follow.connection))
            } else {
                PFLabel(text: "Following", symbol: "dot.radiowaves.left.and.right", color: Color(nsColor: PF.brand)).help("The app looks for new objects each 30 seconds while it is open.")
            }
            Button("Stop") { app.follows.stop(follow) }.controlSize(.small).help("Stop following this folder")
        }
        .fixedSize()
    }
}
