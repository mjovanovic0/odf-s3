"""HTTPS server for the milestone 0 checks. Counts the requests that got through TLS.

usage: local_server.py PORT CERT KEY COUNT_FILE [CLIENT_CA]
"""
import http.server, json, ssl, sys

port, cert, key, count_file = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
client_ca = sys.argv[5] if len(sys.argv) > 5 else None
count = 0


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        global count
        count += 1
        with open(count_file, "w") as f:
            f.write(str(count))
        headers, code = {}, 200
        subject = self.connection.getpeercert() if client_ca else None
        name = dict(x[0] for x in subject["subject"]).get("commonName") if subject else None
        authorized = name or self.headers.get("Authorization") == "Bearer local-test-token"
        if self.path == "/redirect":
            body, code, headers = b"", 307, {"Location": "/version"}
        elif authorized:
            body = json.dumps({"user": name or "token"}).encode()
        else:
            body, code = json.dumps({"reason": "Unauthorized"}).encode(), 401
        self.send_response(code)
        for k, v in headers.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
if client_ca:
    context.load_verify_locations(client_ca)
    context.verify_mode = ssl.CERT_REQUIRED
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
