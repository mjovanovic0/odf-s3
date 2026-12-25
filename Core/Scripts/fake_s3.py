"""A stand-in S3 server for trying the app: checks no signatures, holds made-up data,
and keeps changes only until it stops.

usage: fake_s3.py PORT [CERT KEY]

The access key chooses the behaviour: "demo" works, "wrong" is unknown, "nolist" may not list buckets,
"clock" is told its clock is off. Some buckets misbehave, see BUCKETS.
FAKE_S3_DELAY makes each change take that many seconds.
"""
import bisect, datetime, gzip, hashlib, html, http.server, io, json, os, re, ssl, struct, sys, tarfile, threading, time, zipfile, zlib
from urllib.parse import parse_qs, unquote, urlsplit
from xml.sax.saxutils import escape

port = int(sys.argv[1])
DELAY = float(os.environ.get("FAKE_S3_DELAY", 0))
NOW = datetime.datetime(2026, 12, 23, 16, 42, tzinfo=datetime.timezone.utc)


def png(width, height):
    rows = b"".join(b"\0" + b"".join(bytes((x * 255 // width, y * 255 // height, 160)) for x in range(width)) for y in range(height))
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def tar_gz():
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as archive:
        for name, size in [("app/bin/platform-api", 300_000), ("app/config/application.yaml", 812), ("app/README.md", 2400)]:
            info = tarfile.TarInfo(name)
            info.size = size
            archive.addfile(info, io.BytesIO(b"x" * size))
    return out.getvalue()


def zip_file():
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("site/index.html", "<h1>Hi</h1>")
        archive.writestr("site/čšž.txt", "x" * 5000)
    return out.getvalue()


LOG = "".join(f"2026-12-23T16:{i // 60 % 60:02}:{i % 60:02}Z INFO request {i} handled in {i * 7 % 90} ms\n" for i in range(40000)).encode()
MANIFEST = json.dumps({"release": "2026.12.3", "commit": "4fa81c2", "artifacts": ["platform-api.tar.gz", "platform-ui.tar.gz"]}).encode()
YAML = b"""apiVersion: apps/v1
kind: Deployment
metadata:
  name: platform-api
  labels:
    app: platform-api
spec:
  replicas: 3
  template:
    spec:
      containers:
        - name: api
          image: registry.example.com/platform-api:2026.12.3 # pinned
"""
MARKDOWN = b"""# Release notes

Version **2026.12.3** fixes *two* problems. See [the handbook](https://example.com/handbook) or run `deploy.sh`.

## Fixed

- Uploads above 5 GB
  - including multipart ones
- The clock warning

1. First
2. Second

> Back up before you upgrade.

```sh
helm upgrade platform ./chart
```

| Part | Version |
| --- | --- |
| api | 3.1 |
| ui | 2.8 |

![tracking pixel](http://127.0.0.1:%d/remote-image.png)
<script>alert(1)</script>
""" % port

# key -> (body, content type, content encoding)
R = "releases/2026/"
ARTIFACTS = {
    R + "11/notes.txt": (b"November\n", "text/plain", None),
    R + "12/notes.txt": (b"December\n", "text/plain", None),
    R + "checksums.txt": (b"9b2e41c0  platform-api.tar.gz\n1c44f0aa  platform-ui.tar.gz\n", "text/plain", None),
    R + "manifest.json": (MANIFEST, "application/json", None),
    R + "platform-api.tar.gz": (tar_gz(), "application/gzip", None),
    R + "release-notes.md": (MARKDOWN, "text/markdown", None),
    "previews/broken.json": (b'{\n  "a": 1,\n  "b" 2\n}\n', "application/json", None),
    "previews/deployment.yaml": (YAML, "application/yaml", None),
    "previews/pom.xml": (b"<project><modelVersion>4.0.0</modelVersion><!-- note --><dependencies><dependency><groupId>a.b</groupId></dependency></dependencies></project>", "application/xml", None),
    "previews/Cargo.toml": (b'[package]\nname = "demo"\nedition = 2024\n\n[dependencies]\nserde = "1.0" # json\n', None, None),
    "previews/people.csv": ("name;city;score\nAna;Zagreb;1,5\n\"Novak; Ivo\";Čakovec;2,25\n".encode(), "text/csv", None),
    "previews/server.log": (LOG, "text/plain", None),
    "previews/server.log.gz": (gzip.compress(LOG, mtime=0), "application/gzip", None),
    "previews/packed.json": (gzip.compress(MANIFEST, mtime=0), "application/json", "gzip"),
    "previews/packed-large.log": (gzip.compress(LOG, compresslevel=0, mtime=0) * 6, "text/plain", "gzip"),
    "previews/gradient.png": (png(320, 200), "image/png", None),
    "previews/no-extension": (png(64, 64), "binary/octet-stream", None),
    "previews/site.zip": (zip_file(), "application/zip", None),
    "previews/firmware.bin": (bytes(range(256)) * 40, "application/octet-stream", None),
    "previews/empty.txt": (b"", "text/plain", None),
    "previews/large.mov": (b"\0" * (25 << 20), "video/quicktime", None),
    "previews/": (b"", None, None),
    "names/Žuta mapa/čšž + 100% & a=b?.txt": ("Žuto\n".encode(), "text/plain", None),
    "names/../../escape.txt": (b"stay inside\n", "text/plain", None),
}
BUCKETS = {
    "build-artifacts": ARTIFACTS,
    "many-objects": {f"events/{i:06}.json": (b'{"n": %d}' % i, "application/json", None) for i in range(25000)},
    "empty": {},
    "odf-s3-finder-check": {},
    "reports": {"q3.pdf": (b"%PDF-1.4", "application/pdf", None)},   # may not be listed
    "slow": {"late.txt": (b"late\n", "text/plain", None)},           # takes 8 seconds
    "busy": {"ok.txt": (b"ok\n", "text/plain", None)},               # every first answer is 503
    "breaks": {f"{i:05}.txt": (b"x", "text/plain", None) for i in range(1500)},  # page 2 is denied
}
BUCKETS["versioned"] = {   # keeps old versions, and nobody may change locked/
    "docs/a.txt": (b"a\n", "text/plain", None),
    "docs/b.txt": (b"b\n", "text/plain", None),
    "locked/keep.txt": (b"keep\n", "text/plain", None),
}
# A backup that stopped 9 days ago.
BACKUPS = {f"{folder}/{day:03}.dump": (b"x" * size * (day % 5 + 3), "application/octet-stream", None)
           for folder, size in [("database/full", 9000), ("database/logs", 2500), ("registry", 4000), ("etcd", 900), ("config", 60)] for day in range(9, 40)}
BUCKETS["backups"] = BACKUPS
# Like build-artifacts, with some differences.
BUCKETS["artifacts-copy"] = {k: v for k, v in ARTIFACTS.items() if k.startswith(R) and "ui" not in k and "12/" not in k and k != R + "checksums.txt"} | {
    R + "manifest.json": (MANIFEST.replace(b"4fa81c2", b"77e0b1d"), "application/json", None), R + "old.txt": (b"old\n", "text/plain", None)}
TAGS = {("build-artifacts", R + "manifest.json"): {"team": "platform", "keep-until": "2027-06-30"}}
UPLOADS = {}
META = {}
MODIFIED = {}
CHANGE = threading.Lock()
SORTED = {name: sorted(keys, key=lambda k: k.encode()) for name, keys in BUCKETS.items()}
seen_busy = set()

# Old versions of the bucket "versioned", the newest first: (id, contents or None for a deletion, date).
TODAY = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
ago = lambda days: TODAY - datetime.timedelta(days=days)
for name in BACKUPS:
    MODIFIED["backups", name] = ago(int(name[-8:-5]))
VERSIONS = {key: [("first", BUCKETS["versioned"][key], ago(20))] for key in SORTED["versioned"]}
VERSIONS["docs/a.txt"] = [("a3", BUCKETS["versioned"]["docs/a.txt"], ago(2)), ("a2", (b"a, second\n", "text/plain", None), ago(5)), ("a1", (b"a, first\n", "text/plain", None), ago(20))]
VERSIONS["docs/users.csv"] = [("gone", None, ago(3)), ("u1", (b"name;city\nAna;Zagreb\n", "text/csv", None), ago(20))]
for name in SORTED["versioned"]:
    MODIFIED["versioned", name] = VERSIONS[name][0][2]


def modified(bucket, key):
    return MODIFIED.get((bucket, key)) or NOW - datetime.timedelta(minutes=zlib.crc32(key.encode()) % 600)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self, code, body=b"", headers=(), length=None):
        self.send_response(code)
        self.send_header("x-amz-request-id", "DEMO-REQUEST-1")
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body) if length is None else length))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def fail(self, code, name, message):
        body = f"<?xml version='1.0'?><Error><Code>{name}</Code><Message>{message}</Message><RequestId>DEMO-REQUEST-1</RequestId></Error>"
        self.answer(code, body.encode(), [("Content-Type", "application/xml")])

    def address(self):
        url = urlsplit(self.path)
        name, _, key = unquote(url.path).lstrip("/").partition("/")
        return name, key, {k: v[0] for k, v in parse_qs(url.query, keep_blank_values=True).items()}

    def store(self, bucket, key, value, meta=None):
        """Saves an object, or deletes it when value is None. False when the key is locked."""
        if key.startswith("locked/"):
            return False
        with CHANGE:
            keys, exists = SORTED[bucket], key in BUCKETS[bucket]
            if value is None:
                if exists:
                    del BUCKETS[bucket][key]
                    keys.remove(key)
            else:
                BUCKETS[bucket][key] = value
                if not exists:
                    bisect.insort(keys, key, key=lambda k: k.encode())
            TAGS.pop((bucket, key), None)
            META[bucket, key] = meta or {}
            MODIFIED[bucket, key] = datetime.datetime.now(datetime.timezone.utc)
            if bucket == "versioned":
                old = VERSIONS.setdefault(key, [])
                old.insert(0, (f"v{len(old) + 1}", value, MODIFIED[bucket, key]))
        return True

    def meta(self):
        return {k.lower(): v for k, v in self.headers.items() if k.lower().startswith("x-amz-meta-")}

    def change(self):
        """Common checks for requests that change something. Returns the address and the body, or None."""
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        bucket, key, query = self.address()
        if "Credential=demo/" not in self.headers.get("Authorization", ""):
            self.fail(403, "AccessDenied", "Access Denied")
        elif bucket not in BUCKETS:
            self.fail(404, "NoSuchBucket", "The bucket does not exist")
        else:
            return bucket, key, query, body

    def do_PUT(self):
        if not (request := self.change()):
            return
        bucket, key, query, body = request
        etag = '"' + hashlib.md5(body).hexdigest() + '"'
        if "tagging" in query:
            found = re.findall(r"<Tag>.*?</Tag>", body.decode(), re.S)
            get = lambda tag, name: html.unescape((re.search(f"<{name}>(.*?)</{name}>", tag, re.S) or [0, ""])[1])
            TAGS[bucket, key] = {get(t, "Key"): get(t, "Value") for t in found}
            return self.answer(200)
        if "uploadId" in query:
            if DELAY:
                time.sleep(DELAY)
            if query["uploadId"] not in UPLOADS:
                return self.fail(404, "NoSuchUpload", "The upload does not exist")
            UPLOADS[query["uploadId"]]["parts"][int(query["partNumber"])] = body
            return self.answer(200, headers=[("ETag", etag)])
        if source := self.headers.get("x-amz-copy-source"):
            source, _, version = source.partition("?versionId=")
            source_bucket, _, source_key = unquote(source).lstrip("/").partition("/")
            if version:
                found = [v for i, v, _ in VERSIONS.get(source_key, []) if i == unquote(version) and v]
                if source_bucket != "versioned" or not found:
                    return self.fail(404, "NoSuchVersion", "The version does not exist")
                if not self.store(bucket, key, found[0]):
                    return self.fail(403, "AccessDenied", "Access Denied")
                return self.answer(200, b"<?xml version='1.0'?><CopyObjectResult><ETag>x</ETag></CopyObjectResult>", [("Content-Type", "application/xml")])
            if source_key not in BUCKETS.get(source_bucket, {}):
                return self.fail(404, "NoSuchKey", "The key does not exist")
            tags = TAGS.get((source_bucket, source_key))
            if not self.store(bucket, key, BUCKETS[source_bucket][source_key], META.get((source_bucket, source_key))):
                return self.fail(403, "AccessDenied", "Access Denied")
            if tags:
                TAGS[bucket, key] = tags
            return self.answer(200, f"<?xml version='1.0'?><CopyObjectResult><ETag>x</ETag></CopyObjectResult>".encode(), [("Content-Type", "application/xml")])
        if DELAY:
            time.sleep(DELAY)
        if not self.store(bucket, key, (body, self.headers.get("Content-Type"), self.headers.get("Content-Encoding")), self.meta()):
            return self.fail(403, "AccessDenied", "Access Denied")
        self.answer(200, headers=[("ETag", etag)])

    def do_POST(self):
        if not (request := self.change()):
            return
        bucket, key, query, body = request
        if "delete" in query:
            if not (self.headers.get("Content-MD5") or any(h.lower().startswith("x-amz-checksum-") for h in self.headers)):
                return self.fail(400, "InvalidRequest", "Missing required header for this request: Content-MD5")
            keys = [html.unescape(k) for k in re.findall(r"<Key>(.*?)</Key>", body.decode(), re.S)]
            if len(keys) > 1000:
                return self.fail(400, "MalformedXML", "Too many keys")
            if DELAY:
                time.sleep(DELAY)
            errors = "".join(f"<Error><Key>{escape(k)}</Key><Code>AccessDenied</Code><Message>Access Denied</Message></Error>" for k in keys if not self.store(bucket, k, None))
            return self.answer(200, f"<?xml version='1.0'?><DeleteResult>{errors}</DeleteResult>".encode(), [("Content-Type", "application/xml")])
        if "uploads" in query:
            upload = f"upload-{len(UPLOADS) + 1}"
            UPLOADS[upload] = {"parts": {}, "type": self.headers.get("Content-Type"), "meta": self.meta()}
            return self.answer(200, f"<?xml version='1.0'?><InitiateMultipartUploadResult><UploadId>{upload}</UploadId></InitiateMultipartUploadResult>".encode())
        if query.get("uploadId") in UPLOADS:
            upload = UPLOADS.pop(query["uploadId"])
            parts = upload["parts"]
            if not self.store(bucket, key, (b"".join(parts[n] for n in sorted(parts)), upload["type"], None), upload["meta"]):
                return self.fail(403, "AccessDenied", "Access Denied")
            return self.answer(200, b"<?xml version='1.0'?><CompleteMultipartUploadResult><ETag>x</ETag></CompleteMultipartUploadResult>")
        self.fail(501, "NotImplemented", "Not implemented")

    def do_DELETE(self):
        if not (request := self.change()):
            return
        bucket, key, query, _ = request
        if "uploadId" in query:
            UPLOADS.pop(query["uploadId"], None)
        elif "tagging" in query:
            TAGS.pop((bucket, key), None)
        elif not self.store(bucket, key, None):
            return self.fail(403, "AccessDenied", "Access Denied")
        self.answer(204)

    def do_GET(self):
        url = urlsplit(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query, keep_blank_values=True).items()}
        user = re.search(r"Credential=([^/]+)/", self.headers.get("Authorization", ""))
        user = user.group(1) if user else None
        if user is None:
            return self.fail(403, "AccessDenied", "No keys")
        if user == "wrong":
            return self.fail(403, "InvalidAccessKeyId", "The access key does not exist")
        if user == "clock":
            return self.fail(403, "RequestTimeTooSkewed", "The time differs too much")
        name, _, key = unquote(url.path).lstrip("/").partition("/")
        if not name:
            if user == "nolist":
                return self.fail(403, "AccessDenied", "Access Denied")
            rows = "".join(f"<Bucket><Name>{b}</Name><CreationDate>2026-01-05T08:00:00.000Z</CreationDate></Bucket>" for b in sorted(BUCKETS))
            return self.answer(200, f"<?xml version='1.0'?><ListAllMyBucketsResult><Buckets>{rows}</Buckets></ListAllMyBucketsResult>".encode())
        if name not in BUCKETS:
            return self.fail(404, "NoSuchBucket", "The bucket does not exist")
        if "versioning" in query:
            return self.answer(200, f"<?xml version='1.0'?><VersioningConfiguration>{'<Status>Enabled</Status>' if name == 'versioned' else ''}</VersioningConfiguration>".encode())
        if "versions" in query:
            return self.versions(name, query)
        if "uploads" in query:   # For the checks: how many uploads were left unfinished.
            return self.answer(200, "".join(f"<Upload><UploadId>{u}</UploadId></Upload>" for u in UPLOADS).join(["<ListMultipartUploadsResult>", "</ListMultipartUploadsResult>"]).encode())
        if not key:
            return self.list(name, query)
        old = next((v for i, v, _ in VERSIONS.get(key, []) if name == "versioned" and i == query.get("versionId")), None)
        if key not in BUCKETS[name] and not old:
            return self.fail(404, "NoSuchKey", "The key does not exist")
        if "tagging" in query:
            rows = "".join(f"<Tag><Key>{escape(k)}</Key><Value>{escape(v)}</Value></Tag>" for k, v in TAGS.get((name, key), {}).items())
            return self.answer(200, f"<?xml version='1.0'?><Tagging><TagSet>{rows}</TagSet></Tagging>".encode())
        body, kind, encoding = old or BUCKETS[name][key]
        etag = '"' + hashlib.md5(body).hexdigest() + '"'
        headers = [("ETag", etag), ("Last-Modified", modified(name, key).strftime("%a, %d %b %Y %H:%M:%S GMT")), *META.get((name, key), {"x-amz-meta-team": "platform"}).items()]
        if kind:
            headers.append(("Content-Type", kind))
        if encoding:
            headers.append(("Content-Encoding", encoding))
        if self.headers.get("If-Match", etag) != etag:
            return self.fail(412, "PreconditionFailed", "Changed")
        part = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if part and self.command == "GET":
            start, end = int(part.group(1)), min(int(part.group(2)), len(body) - 1)
            headers.append(("Content-Range", f"bytes {start}-{end}/{len(body)}"))
            return self.answer(206, body[start:end + 1], headers)
        self.answer(200, body, headers)

    do_HEAD = do_GET

    def versions(self, bucket, query):
        prefix, limit = query.get("prefix", ""), min(int(query.get("max-keys", 1000)), 3)   # Small pages, so that the checks need several.
        source = VERSIONS if bucket == "versioned" else {k: [("null", v, modified(bucket, k))] for k, v in BUCKETS[bucket].items()}
        every = [(k, *v, n == 0) for k in sorted(source) if k.startswith(prefix) for n, v in enumerate(source[k])]
        if marker := query.get("key-marker"):
            start = next((n + 1 for n, v in enumerate(every) if v[0] == marker and v[1] == query.get("version-id-marker")), len(every))
            every = every[start:]
        page, more = every[:limit], len(every) > limit
        rows = "".join(f"<{'Version' if v else 'DeleteMarker'}><Key>{escape(k)}</Key><VersionId>{i}</VersionId><IsLatest>{'true' if latest else 'false'}</IsLatest>"
                       f"<LastModified>{date.strftime('%Y-%m-%dT%H:%M:%S.000Z')}</LastModified>{f'<Size>{len(v[0])}</Size>' if v else ''}</{'Version' if v else 'DeleteMarker'}>"
                       for k, i, v, date, latest in page)
        marker = f"<NextKeyMarker>{escape(page[-1][0])}</NextKeyMarker><NextVersionIdMarker>{page[-1][1]}</NextVersionIdMarker>" if more else ""
        self.answer(200, f"<?xml version='1.0'?><ListVersionsResult><IsTruncated>{'true' if more else 'false'}</IsTruncated>{marker}{rows}</ListVersionsResult>".encode(),
                    [("Content-Type", "application/xml")])

    def list(self, bucket, query):
        prefix, limit, after = query.get("prefix", ""), int(query.get("max-keys", 1000)), query.get("continuation-token", "")
        if bucket == "reports" or (bucket == "breaks" and after):
            return self.fail(403, "AccessDenied", "Access Denied")
        if bucket == "slow":
            time.sleep(8)
        if bucket == "busy" and self.path not in seen_busy:
            seen_busy.add(self.path)
            return self.fail(503, "SlowDown", "Reduce your request rate")
        keys = SORTED[bucket]
        index = bisect.bisect_right(keys, after.encode(), key=lambda k: k.encode()) if after else bisect.bisect_left(keys, prefix.encode(), key=lambda k: k.encode())
        folders, objects, last = [], [], None
        while index < len(keys) and keys[index].startswith(prefix) and len(folders) + len(objects) < limit:
            rest = keys[index][len(prefix):]
            if "/" in rest and query.get("delimiter"):
                folder = prefix + rest.split("/")[0] + "/"
                folders.append(folder)
                while index < len(keys) and keys[index].startswith(folder):
                    last = keys[index]
                    index += 1
            else:
                last = keys[index]
                objects.append(last)
                index += 1
        more = index < len(keys) and keys[index].startswith(prefix)
        rows = "".join(f"<Contents><Key>{escape(k)}</Key><LastModified>{modified(bucket, k).strftime('%Y-%m-%dT%H:%M:%S.%f')[:-3] + 'Z'}</LastModified>"
                       f"<ETag>&quot;{hashlib.md5(BUCKETS[bucket][k][0]).hexdigest()}&quot;</ETag><Size>{len(BUCKETS[bucket][k][0])}</Size><StorageClass>STANDARD</StorageClass></Contents>"
                       for k in objects)
        rows += "".join(f"<CommonPrefixes><Prefix>{escape(f)}</Prefix></CommonPrefixes>" for f in folders)
        token = f"<NextContinuationToken>{escape(last)}</NextContinuationToken>" if more else ""
        self.answer(200, f"<?xml version='1.0' encoding='UTF-8'?><ListBucketResult><IsTruncated>{'true' if more else 'false'}</IsTruncated>{token}{rows}</ListBucketResult>".encode(),
                    [("Content-Type", "application/xml")])

    def log_message(self, *args):
        pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # Clients that refuse the certificate hang up.


server = Server(("127.0.0.1", port), Handler)
if len(sys.argv) > 3:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[2], sys.argv[3])
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
server.serve_forever()
