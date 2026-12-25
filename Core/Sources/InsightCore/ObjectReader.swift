import Foundation
import PreviewCore
import S3Core

/// Reads the contents of an object from its start, unpacked if it is gzip.
public enum ObjectReader {
    /// - Parameter body: gets one piece after the other, and returns false to stop.
    public static func pieces(_ service: S3Service, bucket: String, _ object: S3Object, size: Int = 4 << 20, _ body: (Data) throws -> Bool) async throws {
        var offset: Int64 = 0, gunzip: Gunzip?, isFirst = true
        while offset < object.size {
            try Task.checkCancellation()
            // The first piece shows if the object is worth reading at all.
            let piece = try await service.read(bucket: bucket, object, from: offset, count: isFirst ? min(size, 256 << 10) : size, isRaw: true)
            offset += Int64(piece.count)
            if isFirst, isGzip(piece) { gunzip = Gunzip() }
            isFirst = false
            var goesOn = true
            if let gunzip {
                try gunzip.feed(piece) {
                    try Task.checkCancellation()
                    goesOn = try body($0)
                    return goesOn
                }
            } else { goesOn = try body(piece) }
            if !goesOn { return }
        }
        if let gunzip, !gunzip.isFinished { throw ArchiveProblem(message: "The gzip data ends too early.") }
    }

    /// The whole contents, unpacked, or nil if they are longer than the limit.
    public static func start(_ service: S3Service, bucket: String, _ object: S3Object, limit: Int) async throws -> Data? {
        var data = Data()
        try await pieces(service, bucket: bucket, object) {
            data += $0
            return data.count <= limit
        }
        return data.count <= limit ? data : nil
    }

    private static func isGzip(_ data: Data) -> Bool { data.starts(with: [0x1F, 0x8B]) }
}

/// The lines around one line of a large text.
public struct TextWindow: Sendable {
    public var text: String
    /// Counted from 1.
    public var firstLine: Int
    public var isWhole: Bool

    /// Reads from the start, because only that shows where a line is.
    public static func read(_ service: S3Service, bucket: String, _ object: S3Object, line: Int, around count: Int = 2000) async throws -> TextWindow {
        var lines: [Data] = [], number = 1, rest = Data(), isWhole = true
        func keep(_ data: Data) {
            if number >= line - count { lines.append(data) }
            number += 1
        }
        try await ObjectReader.pieces(service, bucket: bucket, object) { piece in
            rest += piece
            while let end = rest.firstIndex(of: 10) {
                keep(Data(rest[rest.startIndex..<end]))
                rest = rest[(end + 1)...]
                if number > line + count { isWhole = false; return false }
            }
            rest = Data(rest)
            return true
        }
        if isWhole, !rest.isEmpty { keep(rest) }
        let first = max(1, line - count)
        return TextWindow(text: PlainText.decode(Data(lines.joined(separator: [10]))) ?? "", firstLine: first, isWhole: isWhole && first == 1)
    }
}
