import Foundation
@testable import KubeCore
import Testing

@Suite struct KubeconfigTests {
    static let yaml = """
    apiVersion: v1
    kind: Config
    current-context: a
    clusters:
    - {name: ca, cluster: {server: "https://api.a.example.com:6443", certificate-authority-data: Q0E=}}
    - {name: cb, cluster: {server: "https://api.b.example.com:6443", insecure-skip-tls-verify: true}}
    - {name: bad, cluster: {server: ""}}
    contexts:
    - {name: a, context: {cluster: ca, user: token, namespace: team-a}}
    - {name: b, context: {cluster: cb, user: cert}}
    - {name: e, context: {cluster: ca, user: exec}}
    - {name: both, context: {cluster: ca, user: both}}
    - {name: empty, context: {cluster: ca, user: empty}}
    - {name: old, context: {cluster: ca, user: old}}
    - {name: badcert, context: {cluster: ca, user: badcert}}
    - {name: lost, context: {cluster: gone, user: gone}}
    - {name: noserver, context: {cluster: bad, user: token}}
    users:
    - {name: token, user: {token: SENTINEL}}
    - {name: cert, user: {client-certificate-data: Q0VSVA==, client-key-data: S0VZ}}
    - {name: both, user: {token: SENTINEL, client-certificate-data: Q0VSVA==, client-key-data: S0VZ}}
    - {name: empty, user: {}}
    - {name: old, user: {auth-provider: {name: oidc}}}
    - {name: badcert, user: {client-certificate-data: "%%%", client-key-data: S0VZ}}
    - name: exec
      user:
        exec:
          apiVersion: client.authentication.k8s.io/v1
          command: ./bin/login
          args: [get, token]
          env: [{name: PROFILE, value: lab}]
          provideClusterInfo: true
          interactiveMode: Never
    """

    let config: Kubeconfig
    init() throws { config = try Kubeconfig(yaml: Self.yaml, path: "/home/me/.kube/config") }

    func login(_ name: String) throws -> Kubeconfig.Login { try config.login(for: config.context(named: name)) }

    @Test func contexts() {
        #expect(config.contexts.count == 9)
        #expect(config.currentContext == "a")
        #expect(config.contexts[0] == .init(name: "a", cluster: "ca", user: "token", namespace: "team-a"))
    }

    @Test func clusters() throws {
        let a = try config.cluster(for: config.context(named: "a")), b = try config.cluster(for: config.context(named: "b"))
        #expect(a.server.absoluteString == "https://api.a.example.com:6443")
        #expect(a.authority == Data("CA".utf8))
        #expect(!a.skipsVerification && b.skipsVerification && b.authority == nil)
    }

    @Test func logins() throws {
        guard case .token("SENTINEL") = try login("a") else { Issue.record("token"); return }
        guard case .certificate(let certificate, let key) = try login("b") else { Issue.record("certificate"); return }
        #expect(certificate == Data("CERT".utf8) && key == Data("KEY".utf8))
        guard case .certificate = try login("both") else { Issue.record("certificate goes before token"); return }
        guard case .none = try login("empty") else { Issue.record("empty"); return }
        guard case .exec(let exec) = try login("e") else { Issue.record("exec"); return }
        #expect(exec.command == "/home/me/.kube/bin/login")
        #expect(exec.arguments == ["get", "token"] && exec.environment == ["PROFILE": "lab"] && exec.providesClusterInfo)
    }

    @Test func failures() {
        #expect(throws: Kubeconfig.Failure.unknownContext("x")) { try config.context(named: "x") }
        #expect(throws: Kubeconfig.Failure.unknownUser("gone")) { try login("lost") }
        #expect(throws: Kubeconfig.Failure.unknownCluster("gone")) { try config.cluster(for: config.context(named: "lost")) }
        #expect(throws: Kubeconfig.Failure.unknownCluster("bad")) { try config.cluster(for: config.context(named: "noserver")) }
        #expect(throws: Kubeconfig.Failure.unsupported("auth-provider")) { try login("old") }
        #expect(throws: Kubeconfig.Failure.invalid(path: "/home/me/.kube/config", line: nil, reason: "client-certificate-data is not valid base64")) {
            try login("badcert")
        }
        #expect(throws: Kubeconfig.Failure.missingFile("/nonexistent/config")) {
            try Kubeconfig(contentsOf: URL(filePath: "/nonexistent/config"))
        }
    }

    @Test func invalidYAMLNamesTheLineButNotTheContent() {
        do {
            _ = try Kubeconfig(yaml: "users:\n- name: a\n  user: {token: \"SENTINEL\n", path: "/c")
            Issue.record("should fail")
        } catch {
            guard case Kubeconfig.Failure.invalid(_, let line, _) = error else { Issue.record("\(type(of: error))"); return }
            #expect(line != nil)
            #expect(!"\(error)".contains("SENTINEL"))
        }
    }

    @Test func descriptionsHideSecrets() throws {
        var dumped = ""
        dump(config, to: &dumped)
        dump(try login("a"), to: &dumped)
        #expect(!"\(config) \(try login("a")) \(dumped)".contains("SENTINEL"))
    }

    @Test func credentialCommandOutput() throws {
        guard case .token("t") = try ExecCredential.login(from: Data(#"{"kind":"ExecCredential","status":{"token":"t"}}"#.utf8)) else {
            Issue.record("token"); return
        }
        #expect(throws: ExecCredential.Failure.invalidOutput) { try ExecCredential.login(from: Data("oops".utf8)) }
        #expect(throws: ExecCredential.Failure.invalidOutput) { try ExecCredential.login(from: Data(#"{"status":{}}"#.utf8)) }
    }
}
