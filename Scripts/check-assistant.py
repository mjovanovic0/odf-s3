"""Checks the app as the MCP server of an AI assistant, against stand-in S3 servers with made-up data. Build first.
Your saved connections are not used.

usage: python3 -I Scripts/check-assistant.py
"""
import json, os, pathlib, queue, shutil, socket, subprocess, sys, tempfile, threading, time

root = pathlib.Path(__file__).resolve().parent.parent
program = root / "build/DerivedData/Build/Products/Debug/ODF S3.app/Contents/MacOS/ODF S3"
folder = pathlib.Path(tempfile.mkdtemp(prefix="odf-s3-assistant."))
failed = 0
META = {"io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {}}


def check(name, passed, note=""):
    global failed
    failed += not passed
    print(f"{'PASS' if passed else 'FAIL'}  {name}" + (f": {note}" if note and not passed else ""), flush=True)


class Assistant:
    def __init__(self, port):
        self.process = subprocess.Popen([program, "--mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd="/",
                                        env={"HOME": os.environ["HOME"], "ODF_S3_DEMO": f"--demo|{port}|--log-folder|{folder}"})
        self.lines, self.number = queue.Queue(), 0
        threading.Thread(target=lambda: [self.lines.put(line) for line in self.process.stdout], daemon=True).start()
        threading.Thread(target=self.process.stderr.read, daemon=True).start()

    def send(self, method, params=None, notify=False):
        self.number += 1
        message = {"jsonrpc": "2.0", "method": method, "params": params or {}} | ({} if notify else {"id": self.number})
        self.process.stdin.write(json.dumps(message).encode() + b"\n")
        self.process.stdin.flush()
        return self.number

    def answer(self, timeout=20):
        return json.loads(self.lines.get(timeout=timeout))

    def ask(self, method, params=None):
        self.send(method, params)
        return self.answer()

    def call(self, name, **arguments):
        result = self.ask("tools/call", {"name": name, "arguments": arguments})["result"]
        texts = [part["text"] for part in result["content"]]
        return (texts[0], None) if result["isError"] else (json.loads(texts[0]), texts[1] if len(texts) > 1 else None)


servers = []
try:
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", folder / "key", "-out", folder / "crt", "-days", "30",
                    "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"], check=True, stderr=subprocess.DEVNULL)
    port = 20000 + os.getpid() % 20000
    for extra in ([str(port)], [str(port + 1), folder / "crt", folder / "key"]):
        servers.append(subprocess.Popen([sys.executable, "-I", root / "Core/Scripts/fake_s3.py", *extra]))
    for number in (port, port + 1):
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", number), 1).close()
                break
            except OSError:
                time.sleep(0.1)

    app = Assistant(port)
    hello = app.ask("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "check", "version": "1"}})
    check("Starts without a window and says what it is", hello["result"]["serverInfo"]["name"] == "odf-s3")
    app.send("notifications/initialized", notify=True)
    buckets = [(b.get("cluster"), b["connection"], b["bucket"]) for b in app.call("list_buckets")[0]["buckets"]]
    check("Shows only the selected buckets", len(buckets) == 7 and ("cluster-a", "build-artifacts", "build-artifacts") in buckets and not any(b[2] == "busy" for b in buckets), buckets)
    check("Refuses another bucket of the same account", "did not select" in app.call("list_objects", bucket="busy")[0])

    page = app.call("list_objects", bucket="build-artifacts", prefix="releases/2026/")[0]
    check("Lists folders and objects", page["folders"] == ["releases/2026/11/", "releases/2026/12/"] and len(page["objects"]) == 4 and "next_page" not in page, page)
    first = app.call("list_objects", bucket="many-objects", prefix="events/")[0]
    second = app.call("list_objects", bucket="many-objects", prefix="events/", page=first["next_page"])[0]
    check("Gives the next page", len(first["objects"]) == 200 and second["objects"][0]["key"] == "events/000200.json", second["objects"][:1])
    details = app.call("object_details", bucket="build-artifacts", key="releases/2026/manifest.json")[0]
    check("Gives the details of an object", details["content_type"] == "application/json" and details["metadata"] == {"team": "platform"}, details)

    info, text = app.call("read_object", bucket="build-artifacts", key="releases/2026/manifest.json")
    check("Reads a small object", json.loads(text)["release"] == "2026.12.3" and "next_offset" not in info, info)
    parts, offset = [], 0
    while offset is not None:
        info, text = app.call("read_object", bucket="build-artifacts", key="previews/server.log", offset=offset)
        parts.append(text)
        offset = info.get("next_offset")
    whole = "".join(parts)
    check("Reads a large object in parts", len(parts) > 5 and len(whole.encode()) == info["size"] and "INFO request 39999 " in whole, (len(parts), info))
    check("Keeps characters that are not ASCII", app.call("read_object", bucket="build-artifacts", key="names/Žuta mapa/čšž + 100% & a=b?.txt")[1] == "Žuto\n")
    for key in ("previews/firmware.bin", "previews/gradient.png", "previews/no-extension", "releases/2026/platform-api.tar.gz", "previews/site.zip"):
        check(f"Does not read {key}", app.call("read_object", bucket="build-artifacts", key=key)[0] == "This object is not text. Only its details are available.")

    parts, offset = [], 0
    while offset is not None:
        info, text = app.call("read_object", bucket="build-artifacts", key="previews/server.log.gz", offset=offset)
        parts.append(text)
        offset = info.get("next_offset")
    check("Unpacks a .gz log", "".join(parts) == whole and json.loads(app.call("read_object", bucket="build-artifacts", key="previews/packed.json")[1])["commit"] == "4fa81c2", len(parts))

    for name, needle, arguments in [("Explains a missing object", "no longer exists", dict(bucket="build-artifacts", key="none")),
                                    ("Explains rejected keys", "did not accept these keys", dict(bucket="empty", key="a")),
                                    ("Explains an untrusted certificate", "does not trust the certificate", dict(bucket="versioned", key="docs/a.txt"))]:
        said = app.call("read_object", **arguments)[0]
        check(name, needle in said, said)
    said = app.call("list_objects", bucket="reports")[0]
    check("Explains a denied listing", "cannot list objects" in said, said)

    slow = app.send("tools/call", {"name": "list_objects", "arguments": {"bucket": "slow"}})
    started = time.monotonic()
    quick = app.ask("ping")
    check("Answers others during a slow call", quick["id"] == slow + 1 and time.monotonic() - started < 2)
    app.send("notifications/cancelled", {"requestId": slow}, notify=True)
    try:
        late = app.answer(timeout=9)
    except queue.Empty:
        late = None
    check("Sends nothing for a cancelled call", late is None, late)

    modern = Assistant(port)
    found = modern.ask("server/discover", {"_meta": META})["result"]
    check("Supports the current protocol too", found["supportedVersions"] == ["2026-07-28"])
    result = modern.ask("tools/call", {"name": "list_buckets", "_meta": META})["result"]
    check("Works without a session", result["resultType"] == "complete" and not result["isError"], result)

    log = (folder / "assistant-requests.jsonl").read_text()
    entries = [json.loads(line) for line in log.splitlines()]
    check("Logs each S3 request as one of an assistant", len(entries) > 15 and all(e["isFromAssistant"] for e in entries), len(entries))
    check("Logs no keys", "demo-secret" not in log and "Signature" not in log)
    for assistant in (app, modern):
        assistant.process.stdin.close()
    codes = [assistant.process.wait(timeout=5) for assistant in (app, modern)]
    check("Ends when the assistant closes it", codes == [0, 0] and app.lines.empty(), codes)
finally:
    for server in servers:
        server.kill()
    for name in ("app", "modern"):
        if name in globals() and globals()[name].process.poll() is None:
            globals()[name].process.kill()
    shutil.rmtree(folder)
sys.exit(failed > 0)
