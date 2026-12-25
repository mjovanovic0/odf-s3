import InsightCore
import Observation
import S3Core
import SwiftUI
import Synchronization

/// Lets work off the main thread add to a value.
final class Shared<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    init(_ value: Value) { mutex = Mutex(value) }
    func change<Result: Sendable>(_ body: (inout Value) -> Result) -> Result { mutex.withLock { body(&$0) } }
    var value: Value { mutex.withLock { $0 } }
}

/// The scan of one bucket. Kept until the app quits.
@MainActor @Observable
final class ScanModel {
    enum State { case none, running, done, stopped, failed(any Error) }

    let connection: S3Connection, bucket: String
    private(set) var state = State.none
    private(set) var count = 0
    private(set) var size: Int64 = 0
    /// Also after a stop or an error, with what the app read until then.
    private(set) var scan: BucketScan?
    /// Nil when the server does not say.
    private(set) var unfinishedUploads: Int?
    private(set) var date = Date.now
    /// The folder that the map shows.
    var path: [String] = []

    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ connection: S3Connection, bucket: String) { (self.connection, self.bucket) = (connection, bucket) }

    var isRunning: Bool { if case .running = state { true } else { false } }

    func start(_ app: AppModel) {
        guard !isRunning else { return }
        (state, count, size, scan, path, unfinishedUploads) = (.running, 0, 0, nil, [], nil)
        task = Task { [bucket] in
            let shared = Shared(BucketScan())
            var end = State.done
            do {
                let service = try app.service(connection)
                try await service.listAll(bucket: bucket, prefix: "") { [weak self] page in
                    let (count, size) = shared.change { scan in
                        scan.add(page)
                        return (scan.count, scan.size)
                    }
                    await MainActor.run { if let self { (self.count, self.size) = (count, size) } }
                }
                unfinishedUploads = try? await service.unfinishedUploads(bucket: bucket)
            } catch { end = Task.isCancelled || error is CancellationError ? .stopped : .failed(error) }
            if shared.value.count > 0 { scan = shared.value } else if case .done = end { scan = shared.value }
            (date, state) = (.now, end)
        }
    }

    func stop() { task?.cancel() }
}
