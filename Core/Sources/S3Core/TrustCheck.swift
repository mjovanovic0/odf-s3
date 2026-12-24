import Foundation
import Security

/// Evaluates a server's certificate during the TLS handshake. Shared by both ways of sending requests.
struct TrustCheck: Sendable {
    struct Verdict {
        var isAllowed: Bool
        /// Nil when allowed, and when the certificate couldn't be read at all.
        var problem: CertificateProblem?
    }

    let accepted: AcceptedCertificates
    let authorities: [SecCertificate]

    func evaluate(_ trust: SecTrust, host: String, port: Int) -> Verdict {
        addAuthorities(to: trust)
        let isTrusted = SecTrustEvaluateWithError(trust, nil)
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              let certificate = ServerCertificate(leaf) else { return Verdict(isAllowed: false) }
        let problem = CertificateDecision.problem(
            host: host, port: port, certificate: certificate, isTrusted: isTrusted,
            chainIsTrusted: isTrusted || chainIsTrusted(chain, validAt: certificate), accepted: accepted)
        if problem == nil { accepted.record(isTrusted ? .trusted : .accepted(certificate.sha256), host: host, port: port) }
        return Verdict(isAllowed: problem == nil, problem: problem)
    }

    private func addAuthorities(to trust: SecTrust) {
        guard !authorities.isEmpty else { return }
        SecTrustSetAnchorCertificates(trust, authorities as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, false)
    }

    /// Checks the issuer alone, by ignoring the host name and picking a date on which the certificate was valid.
    private func chainIsTrusted(_ chain: [SecCertificate], validAt certificate: ServerCertificate) -> Bool {
        var trust: SecTrust?
        SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateBasicX509(), &trust)
        guard let trust else { return false }
        addAuthorities(to: trust)
        SecTrustSetVerifyDate(trust, min(max(Date.now, certificate.notBefore), certificate.notAfter) as CFDate)
        return SecTrustEvaluateWithError(trust, nil)
    }
}
