import CryptoKit
import Foundation
import Security

/// A client certificate and its private key. Lives in memory only and never enters a keychain.
public struct ClientIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let intermediates: [SecCertificate]

    public enum Failure: Error, Equatable {
        case noCertificate
        case noPrivateKey
        case encryptedKey
        case unsupportedKey
        case keyDoesNotMatch
    }

    /// - Parameters: PEM text, as decoded from `client-certificate-data` and `client-key-data`.
    public init(certificatePEM: Data, keyPEM: Data) throws {
        let certificates = PEM.certificates(in: certificatePEM)
        guard let leaf = certificates.first else { throw Failure.noCertificate }
        let key = try Self.privateKey(keyPEM)
        guard let keyPublic = SecKeyCopyPublicKey(key), let leafPublic = SecCertificateCopyKey(leaf),
              SecKeyCopyExternalRepresentation(keyPublic, nil) as Data?
                == SecKeyCopyExternalRepresentation(leafPublic, nil) as Data? else { throw Failure.keyDoesNotMatch }
        guard let identity = SecIdentityCreate(nil, leaf, key) else { throw Failure.unsupportedKey }
        self.identity = identity
        intermediates = Array(certificates.dropFirst())
    }

    static func privateKey(_ pem: Data) throws -> SecKey {
        let blocks = PEM.blocks(in: pem)
        if blocks.contains(where: { $0.label == "ENCRYPTED PRIVATE KEY" }) { throw Failure.encryptedKey }
        guard let block = blocks.first(where: { $0.label.hasSuffix("PRIVATE KEY") }) else { throw Failure.noPrivateKey }

        // Security wants RSA keys as PKCS#1 and EC keys as X9.63. CryptoKit does the EC conversion.
        if block.label == "RSA PRIVATE KEY" { return try secKey(block.der, kSecAttrKeyTypeRSA) }
        if let x963 = ellipticKey(block.der) { return try secKey(x963, kSecAttrKeyTypeECSECPrimeRandom) }
        if block.label == "PRIVATE KEY", let pkcs1 = PEM.pkcs8Payload(block.der) { return try secKey(pkcs1, kSecAttrKeyTypeRSA) }
        throw Failure.unsupportedKey
    }

    private static func ellipticKey(_ der: Data) -> Data? {
        (try? P256.Signing.PrivateKey(derRepresentation: der))?.x963Representation
            ?? (try? P384.Signing.PrivateKey(derRepresentation: der))?.x963Representation
            ?? (try? P521.Signing.PrivateKey(derRepresentation: der))?.x963Representation
    }

    private static func secKey(_ data: Data, _ type: CFString) throws -> SecKey {
        let attributes = [kSecAttrKeyType: type, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let key = SecKeyCreateWithData(data as CFData, attributes, nil) else { throw Failure.unsupportedKey }
        return key
    }
}

public enum PEM {
    struct Block { var label: String; var der: Data }

    static func blocks(in data: Data) -> [Block] {
        var blocks: [Block] = [], label: String?, body = ""
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("-----BEGIN "), line.hasSuffix("-----") {
                label = String(line.dropFirst(11).dropLast(5))
                body = ""
            } else if line.hasPrefix("-----END "), let current = label {
                if let der = Data(base64Encoded: body) { blocks.append(Block(label: current, der: der)) }
                label = nil
            } else if label != nil, !line.contains(":") {
                body += line
            }
        }
        return blocks
    }

    public static func certificates(in data: Data) -> [SecCertificate] {
        blocks(in: data).filter { $0.label == "CERTIFICATE" }
            .compactMap { SecCertificateCreateWithData(nil, $0.der as CFData) }
    }

    /// The key inside a PKCS#8 wrapper: SEQUENCE { INTEGER version, SEQUENCE algorithm, OCTET STRING key }.
    static func pkcs8Payload(_ der: Data) -> Data? {
        var bytes = [UInt8](der)[...]
        func next(_ tag: UInt8) -> ArraySlice<UInt8>? {
            guard bytes.popFirst() == tag, let first = bytes.popFirst() else { return nil }
            var length = Int(first)
            if first & 0x80 != 0 {
                let count = Int(first & 0x7F)
                guard (1...4).contains(count), bytes.count >= count else { return nil }
                length = bytes.prefix(count).reduce(0) { $0 << 8 | Int($1) }
                bytes = bytes.dropFirst(count)
            }
            guard bytes.count >= length else { return nil }
            defer { bytes = bytes.dropFirst(length) }
            return bytes.prefix(length)
        }
        guard let outer = next(0x30) else { return nil }
        bytes = outer
        guard next(0x02) != nil, next(0x30) != nil, let key = next(0x04) else { return nil }
        return Data(key)
    }
}
