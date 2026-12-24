import Foundation
import zlib

public struct ArchiveEntry: Equatable, Sendable {
    public var path: String
    public var size: Int64
}

public struct ArchiveListing: Equatable, Sendable {
    public static let limit = 20_000
    public var entries: [ArchiveEntry] = []
    public var isCut = false
}

public struct ArchiveProblem: Error, Equatable, Sendable {
    public var message: String
    public init(message: String) { self.message = message }
}

/// Unpacks gzip piece by piece, including files made of several gzip parts.
public final class Gunzip {
    private var stream = z_stream()
    public private(set) var isFinished = false

    public init() { inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) }
    deinit { inflateEnd(&stream) }

    /// Passes on the unpacked bytes. `body` returns false to stop early.
    public func feed(_ data: Data, _ body: (Data) throws -> Bool) throws {
        var input = [UInt8](data)
        var output = [UInt8](repeating: 0, count: 256 * 1024)
        try input.withUnsafeMutableBufferPointer { source in
            guard let start = source.baseAddress else { return }
            stream.next_in = start
            stream.avail_in = UInt32(source.count)
            var hasMore = true
            while hasMore {
                if isFinished {
                    // Anything but another gzip part after the end is padding.
                    guard stream.avail_in > 0, stream.next_in.pointee == 0x1F else { return }
                    inflateReset(&stream)
                    isFinished = false
                }
                let capacity = output.count
                let (code, count) = output.withUnsafeMutableBufferPointer { target in
                    stream.next_out = target.baseAddress
                    stream.avail_out = UInt32(capacity)
                    let code = inflate(&stream, Z_NO_FLUSH)
                    return (code, capacity - Int(stream.avail_out))
                }
                if count > 0, try !body(Data(output[..<count])) { return }
                switch code {
                case Z_STREAM_END: isFinished = true
                case Z_OK: hasMore = stream.avail_in > 0 || stream.avail_out == 0
                case Z_BUF_ERROR: hasMore = false
                default: throw ArchiveProblem(message: "The gzip data is damaged.")
                }
            }
        }
    }

    /// The first `limit` unpacked bytes, and whether there is more.
    public static func start(of data: Data, limit: Int) throws -> (data: Data, isCut: Bool) {
        let gunzip = Gunzip()
        var result = Data()
        try gunzip.feed(data) { piece in
            result.append(piece)
            return result.count <= limit
        }
        return (Data(result.prefix(limit)), result.count > limit || !gunzip.isFinished)
    }
}

/// Lists a TAR file as it streams past, without keeping its contents.
public struct TarReader {
    public private(set) var listing = ArchiveListing()
    private var buffer = Data()
    private var skip: Int64 = 0
    private var longName: String?
    private var extendedSize: Int64?
    private var isDone = false

    public init() {}

    /// Returns false when there is nothing more to read.
    public mutating func feed(_ data: Data) throws -> Bool {
        var data = data
        if skip > 0 {
            let jump = Int(min(skip, Int64(data.count)))
            skip -= Int64(jump)
            data = data.dropFirst(jump)
        }
        buffer.append(data)
        while !isDone, buffer.count >= 512 {
            let header = [UInt8](buffer.prefix(512))
            if header.allSatisfy({ $0 == 0 }) { isDone = true; break }
            guard Self.hasValidChecksum(header), let size = Self.number(header[124..<136]), size >= 0, size < 1 << 60 else {
                throw ArchiveProblem(message: listing.entries.isEmpty ? "This is not a TAR archive." : "The TAR archive is damaged.")
            }
            let type = header[156]
            if [UInt8(ascii: "L"), UInt8(ascii: "x"), UInt8(ascii: "g"), UInt8(ascii: "K")].contains(type) {
                // Notes about the next entry, such as a long name.
                guard size < 1 << 20 else { throw ArchiveProblem(message: "The TAR archive is damaged.") }
                let total = 512 + Self.padded(size)
                guard buffer.count >= total else { return true }
                let body = Data(buffer.dropFirst(512).prefix(Int(size)))
                if type == UInt8(ascii: "L") { longName = Self.text(body[...]) }
                if type == UInt8(ascii: "x") { readNotes(body) }
                buffer = Data(buffer.dropFirst(total))
                continue
            }
            let prefix = header[257..<262].elementsEqual("ustar".utf8) && header[262] == 0 ? Self.text(Data(header[345..<500])[...]) : ""
            let name = Self.text(Data(header[0..<100])[...])
            let realSize = extendedSize ?? size
            guard listing.entries.count < ArchiveListing.limit else {
                listing.isCut = true
                isDone = true
                break
            }
            listing.entries.append(ArchiveEntry(path: longName ?? (prefix.isEmpty ? name : prefix + "/" + name), size: realSize))
            longName = nil
            extendedSize = nil
            let total = 512 + Int64(Self.padded(realSize))
            let jump = min(total, Int64(buffer.count))
            buffer = Data(buffer.dropFirst(Int(jump)))
            skip = total - jump
        }
        return !isDone
    }

    private mutating func readNotes(_ body: Data) {
        // Each is "LENGTH NAME=VALUE\n", where the length counts the whole line.
        var rest = body[...]
        while let space = rest.firstIndex(of: 32), let length = Int(String(decoding: rest[..<space], as: UTF8.self)),
              length > space - rest.startIndex + 1, length <= rest.count {
            let line = String(decoding: rest[(space + 1)..<(rest.startIndex + length - 1)], as: UTF8.self)
            if line.hasPrefix("path=") { longName = String(line.dropFirst(5)) }
            if line.hasPrefix("size="), let size = Int64(line.dropFirst(5)), size >= 0, size < 1 << 60 { extendedSize = size }
            rest = rest.dropFirst(length)
        }
    }

    private static func padded(_ size: Int64) -> Int { Int((size + 511) / 512 * 512) }
    private static func text(_ data: Data.SubSequence) -> String { String(decoding: data.prefix { $0 != 0 }, as: UTF8.self) }

    private static func number(_ field: ArraySlice<UInt8>) -> Int64? {
        // Sizes above 8 GB are stored as a binary number.
        if let first = field.first, first & 0x80 != 0 {
            return field.dropFirst().suffix(8).reduce(0) { $0 << 8 | Int64($1) }
        }
        let text = String(decoding: field.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? 0 : Int64(text, radix: 8)
    }

    private static func hasValidChecksum(_ header: [UInt8]) -> Bool {
        let sum = header.enumerated().reduce(Int64(0)) { $0 + Int64((148..<156).contains($1.offset) ? 32 : $1.element) }
        return number(header[148..<156]) == sum
    }
}

public enum ZipReader {
    /// Lists a ZIP file from the directory at its end.
    public static func list(_ data: Data) throws -> ArchiveListing {
        let damaged = ArchiveProblem(message: "This is not a ZIP archive, or it is damaged.")
        func value(_ offset: Int, _ count: Int) throws -> Int {
            guard offset >= 0, count >= 0, offset <= data.count - count else { throw damaged }
            var result: UInt64 = 0
            for index in (0..<count).reversed() { result = result << 8 | UInt64(data[data.startIndex + offset + index]) }
            guard let result = Int(exactly: result) else { throw damaged }
            return result
        }
        // A comment of up to 65,535 bytes may follow the end record.
        var end = data.count - 22
        while end >= max(0, data.count - 22 - 65_535), try value(end, 4) != 0x0605_4B50 { end -= 1 }
        guard end >= 0, try value(end, 4) == 0x0605_4B50 else { throw damaged }
        var offset = try value(end + 16, 4), count = try value(end + 10, 2)
        if offset == 0xFFFF_FFFF || count == 0xFFFF, end >= 20, try value(end - 20, 4) == 0x0706_4B50 {
            let record = try value(end - 12, 8)
            count = try value(record + 32, 8)
            offset = try value(record + 48, 8)
        }
        var listing = ArchiveListing()
        for _ in 0..<count {
            if listing.entries.count == ArchiveListing.limit { listing.isCut = true; break }
            guard try value(offset, 4) == 0x0201_4B50 else { throw damaged }
            let flags = try value(offset + 8, 2)
            let nameLength = try value(offset + 28, 2), extraLength = try value(offset + 30, 2)
            var size = try value(offset + 24, 4)
            if size == 0xFFFF_FFFF {
                var extra = offset + 46 + nameLength
                let extraEnd = extra + extraLength
                while extra + 4 <= extraEnd {
                    if try value(extra, 2) == 1 { size = try value(extra + 4, 8); break }
                    extra += 4 + (try value(extra + 2, 2))
                }
            }
            _ = try value(offset + 46, 0)
            guard offset + 46 + nameLength <= data.count else { throw damaged }
            let start = data.startIndex + offset + 46, name = data[start..<start + nameLength]
            // Bit 11 means UTF-8. Without it the names are in an old DOS alphabet, though many tools write UTF-8 anyway.
            let path = String(data: name, encoding: .utf8)
                ?? (flags & 0x800 == 0 ? String(data: name, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatin2.rawValue)))) : nil)
                ?? String(decoding: name, as: UTF8.self)
            listing.entries.append(ArchiveEntry(path: path, size: Int64(size)))
            offset += 46 + nameLength + extraLength + (try value(offset + 32, 2))
        }
        return listing
    }
}
