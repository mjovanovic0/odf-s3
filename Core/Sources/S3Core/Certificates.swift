import CryptoKit
import Foundation
import Security

/// What the user needs to see about a server's certificate before deciding on it.
public struct ServerCertificate: Equatable, Sendable {
    public var sha256: String
    public var issuer: String
    public var names: [String]
    public var notBefore: Date
    public var notAfter: Date
    public var isSelfSigned: Bool

    public init(sha256: String, issuer: String, names: [String], notBefore: Date, notAfter: Date, isSelfSigned: Bool) {
        self.sha256 = sha256
        self.issuer = issuer
        self.names = names
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.isSelfSigned = isSelfSigned
    }

    /// SHA-256 of the DER bytes as `AB:CD:…`.
    public static func fingerprint(_ der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

public enum CertificateIssue: Equatable, Sendable {
    /// Self-signed, or signed by an issuer this Mac doesn't know.
    case untrusted
    case expired
    case notYetValid
    /// The certificate is for other names than the host that was contacted.
    case wrongHost
    /// A different certificate was accepted for this host earlier.
    case changed(accepted: String)
}

/// Thrown instead of sending a request. No request byte has left the Mac when this is thrown.
public struct CertificateProblem: Error, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var certificate: ServerCertificate
    /// Every problem found, most important first. Never empty.
    public var issues: [CertificateIssue]

    public enum Choice: Equatable, Sendable { case connectOnce, alwaysTrust, connectAnyway, reviewNew }

    /// What the user may do besides cancelling. A certificate that is expired or belongs to another
    /// host is never saved as trusted, even when it is also self-signed.
    public var choices: [Choice] {
        if case .changed = issues.first { return [.reviewNew] }
        return issues == [.untrusted] ? [.connectOnce, .alwaysTrust] : [.connectAnyway]
    }

    /// The same problem after the user chose to look at the new certificate. It may have no other
    /// fault left than being unknown.
    public var reviewed: CertificateProblem {
        var copy = self
        copy.issues.removeAll { if case .changed = $0 { true } else { false } }
        if copy.issues.isEmpty { copy.issues = [.untrusted] }
        return copy
    }
}

/// How the last connection to a server was allowed.
public enum CertificateState: Equatable, Sendable {
    case trusted
    /// Accepted by the user, with its fingerprint.
    case accepted(String)
}

/// Certificates the user accepted. Each acceptance covers one fingerprint on one host and port.
public final class AcceptedCertificates: @unchecked Sendable {
    private let lock = NSLock()
    private var always: [String: String]
    private var untilQuit: [String: Set<String>] = [:]
    private var states: [String: CertificateState] = [:]

    /// - Parameter always: "host:port" to fingerprint, as saved with a connection.
    public init(always: [String: String] = [:]) {
        self.always = always
    }

    public static func key(host: String, port: Int) -> String { "\(host.lowercased()):\(port)" }

    public func acceptAlways(_ sha256: String, host: String, port: Int) {
        lock.withLock { always[Self.key(host: host, port: port)] = sha256 }
    }

    public func acceptUntilQuit(_ sha256: String, host: String, port: Int) {
        lock.withLock { _ = untilQuit[Self.key(host: host, port: port), default: []].insert(sha256) }
    }

    public func withdraw(host: String, port: Int) {
        lock.withLock {
            always[Self.key(host: host, port: port)] = nil
            untilQuit[Self.key(host: host, port: port)] = nil
            states[Self.key(host: host, port: port)] = nil
        }
    }

    func record(_ state: CertificateState, host: String, port: Int) {
        lock.withLock { states[Self.key(host: host, port: port)] = state }
    }

    /// Nil when no connection was made yet.
    public func state(host: String, port: Int) -> CertificateState? {
        lock.withLock { states[Self.key(host: host, port: port)] }
    }

    /// The part that is saved with a connection.
    public var saved: [String: String] { lock.withLock { always } }

    func isAccepted(_ sha256: String, host: String, port: Int) -> Bool {
        lock.withLock {
            let key = Self.key(host: host, port: port)
            return always[key] == sha256 || untilQuit[key]?.contains(sha256) == true
        }
    }

    func alwaysAccepted(host: String, port: Int) -> String? {
        lock.withLock { always[Self.key(host: host, port: port)] }
    }
}

public enum CertificateDecision {
    /// Decides whether to connect. Returns nil to connect, or the problem to show the user.
    ///
    /// - Parameters:
    ///   - isTrusted: macOS, or the certificate authority in the kubeconfig, fully trusts it for this host.
    ///   - chainIsTrusted: the issuer is trusted, ignoring host name and dates.
    public static func problem(
        host: String, port: Int, certificate: ServerCertificate,
        isTrusted: Bool, chainIsTrusted: Bool, accepted: AcceptedCertificates, now: Date = .now
    ) -> CertificateProblem? {
        if isTrusted || accepted.isAccepted(certificate.sha256, host: host, port: port) { return nil }

        var issues: [CertificateIssue] = []
        if let earlier = accepted.alwaysAccepted(host: host, port: port) { issues.append(.changed(accepted: earlier)) }
        if !chainIsTrusted { issues.append(.untrusted) }
        if now > certificate.notAfter { issues.append(.expired) }
        if now < certificate.notBefore { issues.append(.notYetValid) }
        if !certificate.names.contains(where: { matches(host: host, name: $0) }) { issues.append(.wrongHost) }
        // macOS can refuse for other reasons, such as a weak key.
        if issues.isEmpty { issues.append(.untrusted) }
        return CertificateProblem(host: host, port: port, certificate: certificate, issues: issues)
    }

    /// Host name matching with a wildcard for exactly one leading label.
    static func matches(host: String, name: String) -> Bool {
        let host = host.lowercased(), name = name.lowercased()
        if host == name { return true }
        guard name.hasPrefix("*."), let dot = host.firstIndex(of: "."), dot != host.startIndex else { return false }
        return host[dot...] == name.dropFirst()
    }
}

extension ServerCertificate {
    init?(_ certificate: SecCertificate) {
        let der = SecCertificateCopyData(certificate) as Data
        let oids = [kSecOIDX509V1IssuerName, kSecOIDSubjectAltName] as CFArray
        let values = SecCertificateCopyValues(certificate, oids, nil) as? [String: [String: Any]] ?? [:]
        func entries(_ oid: CFString) -> [[String: Any]] {
            values[oid as String]?[kSecPropertyKeyValue as String] as? [[String: Any]] ?? []
        }
        func text(_ entry: [String: Any]) -> String? { entry[kSecPropertyKeyValue as String] as? String }

        let issuerParts = entries(kSecOIDX509V1IssuerName)
        let commonName = issuerParts.first { $0[kSecPropertyKeyLabel as String] as? String == kSecOIDCommonName as String }
        let names = entries(kSecOIDSubjectAltName)
            .filter { ["DNS Name", "IP Address"].contains($0[kSecPropertyKeyLabel as String] as? String ?? "") }
            .compactMap(text)
        guard let notBefore = SecCertificateCopyNotValidBeforeDate(certificate) as Date?,
              let notAfter = SecCertificateCopyNotValidAfterDate(certificate) as Date? else { return nil }

        self.init(
            sha256: Self.fingerprint(der),
            issuer: commonName.flatMap(text) ?? issuerParts.compactMap(text).joined(separator: ", "),
            names: names,
            notBefore: notBefore,
            notAfter: notAfter,
            isSelfSigned: SecCertificateCopyNormalizedIssuerSequence(certificate) as Data?
                == SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?
        )
    }
}
