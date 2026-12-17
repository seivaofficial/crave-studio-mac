"""Run the real Swift Worker against two loopback services in a temporary directory."""
import base64
import http.server
import json
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from example.queue_server import ROOT, Queue, digest, server

SRC = ROOT / "Sources"


class Fixture(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, body, mime="application/json"):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        return self.headers.get("Authorization") == "Bearer " + self.server.fake_key

    def do_GET(self):
        if self.path != "/v1/models" or not self.authorized():
            return self.send(401, "{}")
        self.send(200, json.dumps({"data": [{"id": self.server.text_model},
                                           {"id": "gpt-image-2.6-sunburst"}]}))

    def do_POST(self):
        if not self.authorized():
            return self.send(403, "{}")
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls.append(self.path)
        usage = {"input_tokens": 15, "output_tokens": 25}
        if self.path == "/v1/responses":
            assert payload["stream"] is True and payload["store"] is False
            assert payload["input"] == 'Тема "Выбор" — пример\nвторая строка'
            assert payload["text"]["format"]["name"] == "editorial_writer"
            text = json.dumps({"title": "Демо", "body": "Готово"})
            msg = {"type": "message", "content": [{"type": "output_text", "text": text}]}
            event = {"type": "response.completed",
                     "response": {"status": "completed", "usage": usage, "output": [msg]}}
            self.send(200, "data: " + json.dumps(event) + "\n\n", "text/event-stream")
        elif self.path == "/v1/images/generations":
            assert payload["quality"] == "high" and payload["size"] == "1024x1280"
            self.send(200, json.dumps({"data": [{"b64_json": self.server.picture}], "usage": usage}))
        else:
            self.send(404, "{}")


def compile_test(tmp, origin, provider):
    # Substitutions apply to disposable test sources only, never the delivered app.
    transport = (SRC / "Transport.swift").read_text()
    transport = transport.replace("https://api.openai.com", provider).replace('"=https"', '"=http"')
    transport = transport.replace("FileManager.default.homeDirectoryForCurrentUser",
                                  "URL(fileURLWithPath: FileManager.default.currentDirectoryPath)")
    assert "api.openai.com" not in transport and "homeDirectoryForCurrentUser" not in transport
    (tmp / "Transport.swift").write_text(transport)
    settings = (SRC / "Settings.swift").read_text()
    lines = []
    for line in settings.splitlines():
        if line.strip().startswith("static let origin ="):
            line = f'  static let origin = "{origin}"'
        if line.strip().startswith("static let images ="):
            line = '  static let images = true'
        lines.append(line)
    (tmp / "Settings.swift").write_text("\n".join(lines))
    (tmp / "Worker.swift").write_text((SRC / "Worker.swift").read_text().replace(
        "var delay: Double = 25", "var delay: Double = 0.1"))
    failure = (SRC / "Keychain.swift").read_text().split("enum Vault")[0]
    (tmp / "Keychain.swift").write_text(failure + """
enum Vault {
  enum Account: String {case openai,device}
  static let api = readLine()
  static let device = readLine()
  static func read(_ account: Account) throws -> String? {
    if account == .device { _ = api; return device }
    return api
  }
  static func write(_ value:String,to account:Account)throws {fatalError()}
  static func removeAPIKey()throws {fatalError()}
}
""")
    shutil.copy(SRC / "Editorial.json", tmp)
    (tmp / "main.swift").write_text("""
import Foundation
import Darwin
umask(0o077)
try Storage.prepare()
let worker = Worker()
worker.start()
dispatchMain()
""")
    subprocess.run(["swiftc", "-swift-version", "5", *map(str, tmp.glob("*.swift")),
                    "-o", str(tmp / "client")], cwd=tmp, check=True)


def exercise(tmp):
    q = Queue(tmp / "queue.sqlite")
    device = secrets.token_hex(32)
    q.enroll(digest(device))
    first = q.add('Тема "Выбор" — пример\nвторая строка', agent="writer")
    second = q.add("Illustration", "carousel", preset="sunburst_cover", index=1)
    with server(q, 0) as cabinet, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as api:
        api.calls = []
        api.picture = base64.b64encode(bytes.fromhex("ffd8ffd9")).decode()
        api.text_model = (SRC / "Settings.swift").read_text().split('let textModel = "')[1].split('"')[0]
        api.fake_key = "sk-" + secrets.token_hex(24)
        compile_test(tmp, f"http://127.0.0.1:{cabinet.server_port}", f"http://127.0.0.1:{api.server_port}")
        for httpd in (api, cabinet):
            threading.Thread(target=httpd.serve_forever, daemon=True).start()
        proc = subprocess.Popen([str(tmp / "client")], cwd=tmp, stdin=subprocess.PIPE, text=True)
        try:
            proc.stdin.write(api.fake_key + "\n" + device + "\n")
            proc.stdin.close()
            deadline = time.monotonic() + 15
            while q.get(second)["state"] != "done" and time.monotonic() < deadline:
                if proc.poll() is not None:
                    raise RuntimeError("Client stopped")
                time.sleep(0.1)
            assert json.loads(q.get(first)["answer"])["body"] == "Готово", q.get(first)["state"]
            assert q.get(second)["image"] == api.picture
            assert api.calls == ["/v1/responses", "/v1/images/generations"]
            assert len(list(tmp.rglob("receipts/*/*.json"))) == 2
            for path in [tmp / "queue.sqlite", *tmp.rglob("*.json")]:
                assert api.fake_key.encode() not in path.read_bytes()
                assert device.encode() not in path.read_bytes()
            print("Worker OK · text, image, two receipts, no provider or Keychain access")
        finally:
            proc.terminate()
            proc.wait(timeout=5)
            api.shutdown()
            cabinet.shutdown()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temp:
        exercise(Path(temp))
