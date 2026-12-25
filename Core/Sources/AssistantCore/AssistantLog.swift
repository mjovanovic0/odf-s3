import Foundation
import S3Core

/// The requests of assistants, one JSON line each, in a folder that the app and its other processes share.
public struct AssistantLog: Sendable {
    public static let limit = 1000
    let file: URL

    public init(folder: URL) { file = folder.appending(path: "assistant-requests.jsonl") }

    /// Several assistants can write at the same time, so the file is locked.
    private func locked<T>(_ flags: Int32, _ lock: Int32, _ body: (FileHandle) throws -> T) throws -> T? {
        let descriptor = open(file.path, flags | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        flock(descriptor, lock)
        defer { flock(descriptor, LOCK_UN) }
        return try body(handle)
    }

    public func add(_ entry: RequestLogEntry) {
        guard var line = try? JSONEncoder().encode(entry) else { return }
        line.append(10)
        _ = try? locked(O_RDWR | O_CREAT, LOCK_EX) { handle in
            let lines = (try handle.readToEnd() ?? Data()).split(separator: 10)
            if lines.count >= Self.limit {
                line = Data(lines.suffix(Self.limit - 1).joined(separator: [10])) + [10] + line
                try handle.truncate(atOffset: 0)
            }
            try handle.write(contentsOf: line)
        }
    }

    /// Oldest first. Skips lines of another version of the app.
    public func entries() -> [RequestLogEntry] {
        let data = (try? locked(O_RDONLY, LOCK_SH) { try $0.readToEnd() }) ?? nil
        return (data ?? Data()).split(separator: 10).suffix(Self.limit).compactMap { try? JSONDecoder().decode(RequestLogEntry.self, from: Data($0)) }
    }

    /// Changes with each new entry, so that a reader knows when to look.
    public var modified: Date? { try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date }

    public func removeAll() throws {
        do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
    }
}
