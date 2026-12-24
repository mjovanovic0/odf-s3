import Foundation
import Testing
@testable import KubeCore

@Suite struct RouteMapTests {
    // The Routes of a real ODF 4.22 cluster, with other names.
    let rgw = "rook-ceph-rgw-ocs-storagecluster-cephobjectstore"
    var routes: [Route] {
        [
            Route(name: "iam", host: "iam.apps.x", service: "iam", targetPort: "iam-https", termination: "reencrypt"),
            Route(name: "noobaa-mgmt", host: "mgmt.apps.x", service: "noobaa-mgmt", targetPort: "mgmt-https", termination: "reencrypt"),
            Route(name: "a-rgw", host: "rgw.apps.x", service: rgw, targetPort: "http", termination: "edge"),
            Route(name: "rgw-secure", host: "rgw-secure.apps.x", service: rgw, targetPort: "https", termination: "reencrypt"),
            Route(name: "s3", host: "s3.apps.x", service: "s3", targetPort: "s3-https", termination: "reencrypt"),
        ]
    }

    @Test func findsTheRouteOfTheService() {
        #expect(RouteMap.endpoint(for: "s3", in: routes)?.absoluteString == "https://s3.apps.x")
        #expect(RouteMap.endpoint(for: "sts", in: routes) == nil)
    }

    @Test func prefersEncryptionAllTheWay() {
        #expect(RouteMap.endpoint(for: rgw, in: routes)?.absoluteString == "https://rgw-secure.apps.x")
        #expect(RouteMap.endpoint(for: rgw, in: routes.filter { $0.name == "a-rgw" })?.absoluteString == "https://rgw.apps.x")
    }

    @Test func skipsRoutesThatCannotServeS3() {
        func only(_ change: (inout Route) -> Void) -> URL? {
            var route = routes[4]
            change(&route)
            return RouteMap.endpoint(for: "s3", in: [route])
        }
        #expect(only { $0.termination = nil } == nil)
        #expect(only { $0.isAdmitted = false } == nil)
        #expect(only { $0.path = "/docs" } == nil)
        #expect(only { $0.targetPort = "metrics" } == nil)
        #expect(only { $0.path = "/" } != nil)
    }

    @Test(arguments: [
        ("s3.openshift-storage.svc", 443, BucketHost.service(name: "s3", namespace: "openshift-storage")),
        ("s3.openshift-storage.svc.cluster.local", 443, .service(name: "s3", namespace: "openshift-storage")),
        ("https://rgw.ns.svc:443", nil, .service(name: "rgw", namespace: "ns")),
        ("s3.example.com", 443, .external(URL(string: "https://s3.example.com")!)),
        ("minio.lab", 9000, .external(URL(string: "http://minio.lab:9000")!)),
        ("svc.example.com", nil, .external(URL(string: "https://svc.example.com")!)),
        ("", 443, nil), ("a..svc", 443, nil),
    ] as [(String, Int?, BucketHost?)]) func hosts(host: String, port: Int?, expected: BucketHost?) {
        #expect(BucketHost(host: host, port: port) == expected)
    }

    @Test func usualAddress() {
        for console in ["https://console.apps.c.example.com", "https://console-openshift-console.apps.c.example.com/"] {
            #expect(RouteMap.usualEndpoint(for: "s3", namespace: "openshift-storage", consoleURL: console)?.absoluteString == "https://s3-openshift-storage.apps.c.example.com")
        }
        #expect(RouteMap.usualEndpoint(for: "rook-ceph-rgw-store", namespace: "ns", consoleURL: "https://console.apps.c")?.absoluteString == "https://store-secure-ns.apps.c")
    }

    @Test func contextsOfOneLoginAreOneCluster() throws {
        let config = try Kubeconfig(yaml: """
        current-context: team-b/api-a:6443/jdoe
        clusters:
        - {name: a, cluster: {server: "https://api.cluster-a.example.com:6443"}}
        - {name: lab, cluster: {server: "https://10.0.0.1:6443"}}
        contexts:
        - {name: team-a/api-a:6443/jdoe, context: {cluster: a, user: jdoe/api-a:6443}}
        - {name: team-b/api-a:6443/jdoe, context: {cluster: a, user: jdoe/api-a:6443}}
        - {name: lab, context: {cluster: lab, user: kubeadmin}}
        - {name: other, context: {cluster: a, user: admin}}
        """, path: "/tmp/none")
        #expect(config.clusterChoices.map(\.context) == ["team-b/api-a:6443/jdoe", "lab", "other"])
        #expect(config.clusterChoices.map(\.suggestedName) == ["cluster-a", "lab", "cluster-a"])
        #expect(config.clusterChoices[0].user == "jdoe")
    }

    @Test func requestForAnAdministrator() {
        let text = Permission.request([Permission("get", "secrets", namespace: "team-d", name: "payments"), Permission("list", "objectbucketclaims", group: "objectbucket.io")],
                                      user: "jdoe", server: "https://api.x:6443")
        #expect(text.contains("- get secrets in namespace team-d, for payments\n- list objectbucketclaims in all namespaces (API group objectbucket.io)"))
    }

    @Test func keysStayHidden() {
        let keys = S3Keys(access: "visible-access", secret: "visible-secret")
        var dumped = ""
        dump(keys, to: &dumped)
        #expect(!"\(keys) \(String(reflecting: keys)) \(dumped)".contains("visible"))
    }
}
