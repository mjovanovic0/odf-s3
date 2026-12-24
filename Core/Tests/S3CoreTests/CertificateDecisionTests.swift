import Foundation
@testable import S3Core
import Testing

@Suite struct CertificateDecisionTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func certificate(_ sha: String = "AA", names: [String] = ["minio.lab.example.com"], from: Double = -10, to: Double = 10) -> ServerCertificate {
        ServerCertificate(sha256: sha, issuer: "Lab", names: names, notBefore: now + from, notAfter: now + to, isSelfSigned: true)
    }

    func issues(_ certificate: ServerCertificate, host: String = "minio.lab.example.com", trusted: Bool = false,
                chain: Bool = false, accepted: AcceptedCertificates = .init()) -> [CertificateIssue]? {
        CertificateDecision.problem(host: host, port: 9000, certificate: certificate, isTrusted: trusted,
                                    chainIsTrusted: chain, accepted: accepted, now: now)?.issues
    }

    @Test func trustedConnectsSilently() { #expect(issues(certificate(), trusted: true, chain: true) == nil) }
    @Test func selfSigned() { #expect(issues(certificate()) == [.untrusted]) }
    @Test func expired() { #expect(issues(certificate(to: -1), chain: true) == [.expired]) }
    @Test func notYetValid() { #expect(issues(certificate(from: 1), chain: true) == [.notYetValid]) }
    @Test func wrongHost() { #expect(issues(certificate(), host: "other.example.com", chain: true) == [.wrongHost]) }
    @Test func severalProblemsAreAllReported() {
        #expect(issues(certificate(to: -1), host: "other.example.com") == [.untrusted, .expired, .wrongHost])
    }
    @Test func refusedForAnotherReasonStillStops() { #expect(issues(certificate(), chain: true) == [.untrusted]) }

    @Test func acceptanceCoversOneCertificateOnOneHostAndPort() {
        let accepted = AcceptedCertificates()
        accepted.acceptAlways("AA", host: "MinIO.lab.example.com", port: 9000)
        #expect(issues(certificate(), accepted: accepted) == nil)
        #expect(issues(certificate(), host: "other.example.com", accepted: accepted) == [.untrusted, .wrongHost])
        #expect(CertificateDecision.problem(host: "minio.lab.example.com", port: 443, certificate: certificate(),
                                            isTrusted: false, chainIsTrusted: false, accepted: accepted, now: now) != nil)
    }

    @Test func changedCertificateIsReportedWithTheEarlierOne() {
        let accepted = AcceptedCertificates(always: ["minio.lab.example.com:9000": "AA"])
        #expect(issues(certificate("BB"), accepted: accepted) == [.changed(accepted: "AA"), .untrusted])
    }

    @Test func untilQuitAndWithdraw() {
        let accepted = AcceptedCertificates()
        accepted.acceptUntilQuit("AA", host: "minio.lab.example.com", port: 9000)
        #expect(issues(certificate(), accepted: accepted) == nil)
        accepted.withdraw(host: "minio.lab.example.com", port: 9000)
        #expect(issues(certificate(), accepted: accepted) == [.untrusted])
    }

    @Test func wildcardCoversExactlyOneLabel() {
        #expect(CertificateDecision.matches(host: "a.apps.example.com", name: "*.apps.example.com"))
        #expect(!CertificateDecision.matches(host: "a.b.apps.example.com", name: "*.apps.example.com"))
        #expect(!CertificateDecision.matches(host: "apps.example.com", name: "*.apps.example.com"))
    }

    @Test func descriptionsHideKeys() {
        let connection = S3Connection(name: "lab", endpoint: URL(string: "https://x.example.com")!, accessKey: "SENTINEL-A", secretKey: "SENTINEL-B")
        var dumped = ""
        dump(connection, to: &dumped)
        #expect(!"\(connection) \(String(reflecting: connection)) \(dumped)".contains("SENTINEL"))
    }

    @Test func choices() {
        func choices(_ issues: [CertificateIssue]) -> [CertificateProblem.Choice] {
            CertificateProblem(host: "h", port: 443, certificate: certificate(), issues: issues).choices
        }
        #expect(choices([.untrusted]) == [.connectOnce, .alwaysTrust])
        #expect(choices([.expired]) == [.connectAnyway])
        #expect(choices([.untrusted, .wrongHost]) == [.connectAnyway])
        #expect(choices([.changed(accepted: "AA"), .untrusted]) == [.reviewNew])
        #expect(CertificateProblem(host: "h", port: 443, certificate: certificate(), issues: [.changed(accepted: "AA")]).reviewed.issues == [.untrusted])
    }
}
