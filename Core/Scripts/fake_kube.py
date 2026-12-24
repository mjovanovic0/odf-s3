"""A stand-in OpenShift API for trying the app: read-only, made-up data.

usage: fake_kube.py PORT S3_PORT [CERT KEY]

The token chooses the user: "admin" sees everything, "jdoe" is a developer with few rights, "nobody" has no
projects, "expired" is refused, "noodf" is on a cluster without ODF, "noroute" on one that exposes no S3 Route,
"slow" waits 6 seconds for claims. Requests are written to stdout, without tokens.
"""
import base64, http.server, json, re, ssl, sys, time
from urllib.parse import urlsplit

port, s3_port = int(sys.argv[1]), int(sys.argv[2])
S = "openshift-storage"
RGW = "rook-ceph-rgw-ocs-storagecluster-cephobjectstore"
MCG_CLASS, RGW_CLASS = "openshift-storage.noobaa.io", "ocs-storagecluster-ceph-rgw"
# namespace, name, storage class, phase, host, port, bucket
CLAIMS = [
    ("team-a", "model-registry", MCG_CLASS, "Bound", "s3.openshift-storage.svc", "443", "model-registry-1f2e"),
    ("team-a", "reports", MCG_CLASS, "Bound", "s3.openshift-storage.svc", "443", "reports"),
    # Opens the stand-in S3 server, so it can be browsed.
    ("team-a", "build-artifacts", MCG_CLASS, "Bound", "localhost", str(s3_port), "build-artifacts"),
    ("team-b", "backups", RGW_CLASS, "Bound", RGW + ".openshift-storage.svc", "443", "backups"),
    ("team-c", "invoices", MCG_CLASS, "Pending", "", "", ""),
    ("team-d", "payments", MCG_CLASS, "Bound", "s3.openshift-storage.svc", "443", "payments"),
]
USERS = [("noobaa-ceph-objectstore-user", "NooBaa"), ("prometheus-user", "StorageCluster"), ("analytics", None)]
PROJECTS = {"jdoe": ["team-a", "team-b", "team-c", "team-d"], "nobody": []}
b64 = lambda text: base64.b64encode(text.encode()).decode()


def allowed(user, verb, resource, namespace, name=None):
    if user not in ("jdoe", "nobody"):
        return True
    if resource == "storageclasses" or name == "console-public":
        return True
    if user == "nobody" or namespace in (None, "", S):
        return False
    if namespace == "team-b" and resource == "objectbucketclaims":
        return False
    return namespace in PROJECTS["jdoe"] and not (namespace == "team-d" and resource == "secrets")


def route(name, service, target, termination):
    return {"metadata": {"name": name}, "spec": {"host": f"{name}-{S}.apps.cluster-a.example.com", "to": {"kind": "Service", "name": service},
            "port": {"targetPort": target}, "tls": {"termination": termination}},
            "status": {"ingress": [{"conditions": [{"type": "Admitted", "status": "True"}]}]}}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self, code, value):
        body = json.dumps(value).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def fail(self, code, reason, message=""):
        self.answer(code, {"kind": "Status", "reason": reason, "message": message, "code": code})

    def user(self):
        return self.headers.get("Authorization", "").removeprefix("Bearer ")

    def do_POST(self):
        path = urlsplit(self.path).path
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        print("POST", path, flush=True)
        if self.user() in ("", "expired"):
            return self.fail(401, "Unauthorized")
        if not path.endswith("/selfsubjectaccessreviews"):
            return self.fail(405, "MethodNotAllowed")
        a = body["spec"]["resourceAttributes"]
        body["status"] = {"allowed": allowed(self.user(), a["verb"], a["resource"], a.get("namespace"), a.get("name"))}
        body["spec"]["resourceAttributes"] = {k: v for k, v in a.items() if v}  # as Kubernetes does
        self.answer(201, body)

    def do_GET(self):
        path, user = urlsplit(self.path).path.strip("/"), self.user()
        print("GET", path, flush=True)
        if user in ("", "expired"):
            return self.fail(401, "Unauthorized")
        if path == "apis":
            names = ["route.openshift.io", "project.openshift.io"] + ([] if user == "noodf" else ["noobaa.io", "objectbucket.io", "ceph.rook.io", "ocs.openshift.io"])
            return self.answer(200, {"groups": [{"name": n} for n in names]})
        if path == "apis/user.openshift.io/v1/users/~":
            return self.answer(200, {"metadata": {"name": user}})
        if path == "apis/project.openshift.io/v1/projects":
            return self.items([{"metadata": {"name": n}} for n in PROJECTS.get(user, [])])
        match = re.fullmatch(r"(?:api/v1|apis/[^/]+/[^/]+)(?:/namespaces/([^/]+))?/([a-z]+)(?:/([^/]+))?", path)
        if not match:
            return self.fail(404, "NotFound")
        namespace, resource, name = match.groups()
        if not allowed(user, "get" if name else "list", resource, namespace, name):
            return self.fail(403, "Forbidden", f"{resource} is forbidden: User cannot do this in {namespace}")
        if name == "console-public":
            return self.answer(200, {"data": {"consoleURL": "https://console-openshift-console.apps.cluster-a.example.com"}})
        claims = [c for c in CLAIMS if namespace in (None, c[0])]
        if resource == "storageclasses":
            return self.items([{"metadata": {"name": MCG_CLASS}, "provisioner": "openshift-storage.noobaa.io/obc"},
                               {"metadata": {"name": RGW_CLASS}, "provisioner": "openshift-storage.ceph.rook.io/bucket"}])
        if resource == "storageclusters":
            return self.items([{"metadata": {"name": "ocs-storagecluster"}, "status": {"version": "4.22.6"}}])
        if resource == "noobaas":
            return self.items([{"metadata": {"name": "noobaa"}}])
        if resource == "objectbucketclaims":
            if user == "slow":
                time.sleep(6)
            return self.items([{"metadata": {"name": c[1], "namespace": c[0]}, "spec": {"storageClassName": c[2]}, "status": {"phase": c[3]}} for c in claims])
        if resource == "cephobjectstoreusers":
            return self.items([{"metadata": {"name": n, "ownerReferences": [{"kind": o}] if o else []}, "spec": {"store": "ocs-storagecluster-cephobjectstore"},
                                "status": {"info": {"secretName": "rook-user-" + n}}} for n, o in USERS])
        if resource == "routes":
            routes = [route("ocs-storagecluster-cephobjectstore", RGW, "http", "edge"), route("ocs-storagecluster-cephobjectstore-secure", RGW, "https", "reencrypt")]
            return self.items(routes + ([] if user == "noroute" else [route("s3", "s3", "s3-https", "reencrypt")]))
        if resource == "configmaps":
            for c in claims:
                if c[1] == name:
                    return self.answer(200, {"data": {"BUCKET_HOST": c[4], "BUCKET_PORT": c[5], "BUCKET_NAME": c[6], "BUCKET_REGION": ""}})
        if resource == "secrets":
            if name.startswith("rook-user-"):
                return self.answer(200, {"data": {"AccessKey": b64("demo"), "SecretKey": b64("demo-secret")}})
            return self.answer(200, {"data": {"AWS_ACCESS_KEY_ID": b64("demo"), "AWS_SECRET_ACCESS_KEY": b64("demo-secret")}})
        self.fail(404, "NotFound")

    def items(self, items):
        # Two to a page, to try reading several.
        start = int((re.search(r"continue=(\d+)", self.path) or [0, 0])[1])
        more = {"continue": str(start + 2)} if start + 2 < len(items) else {}
        self.answer(200, {"metadata": more, "items": items[start:start + 2]})

    def log_message(self, *args):
        pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass


server = Server(("127.0.0.1", port), Handler)
if len(sys.argv) > 4:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[3], sys.argv[4])
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
server.serve_forever()
