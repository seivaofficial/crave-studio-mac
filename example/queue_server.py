"""Reference queue for one Mac. Only the local CLI can enqueue work."""
import argparse
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import subprocess
import sys
import tempfile
import threading
import uuid
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / ".build/Crave Studio Mac.app/Contents/MacOS/CraveStudioMac"
PREFIX = "/api/v1/content-studio/mac/"
ROLES = ["scout", "analyst", "writer", "editor", "checker"]
PRESETS = ["sunburst", "sunburst_cover", "sunburst25", "flare"]
MAX_BYTES = 12_000_000


def digest(token):
    return hashlib.sha256(token.encode("ascii")).hexdigest()


class Queue:
    def __init__(self, path):
        self.path = path
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with self.transaction() as db:
            db.execute("CREATE TABLE IF NOT EXISTS device (id INTEGER PRIMARY KEY, digest TEXT)")
            db.execute("""CREATE TABLE IF NOT EXISTS jobs (
                id TEXT PRIMARY KEY, ticket TEXT UNIQUE, state TEXT, request TEXT, result TEXT)""")

    @contextmanager
    def transaction(self):
        db = sqlite3.connect(self.path, isolation_level=None, timeout=10)
        db.row_factory = sqlite3.Row
        try:
            db.execute("BEGIN IMMEDIATE")
            yield db
            db.commit()
        finally:
            db.close()

    def enroll(self, value):
        if not re.fullmatch("[0-9a-f]{64}", value):
            raise ValueError("Ожидается SHA-256 устройства из команды --enroll.")
        with self.transaction() as db:
            db.execute("INSERT OR IGNORE INTO device VALUES(1, ?)", (value,))
            if db.execute("SELECT digest FROM device WHERE id=1").fetchone()[0] != value:
                raise ValueError("Эта база уже привязана к другому устройству.")

    def registered(self):
        with self.transaction() as db:
            row = db.execute("SELECT digest FROM device WHERE id=1").fetchone()
            return row[0] if row else None

    def add(self, content, kind="post", agent=None, preset=None, index=0):
        if not content.strip() or len(content.encode()) > 32000:
            raise ValueError("Нужен непустой текст до 32 000 байт.")
        if preset and (agent or len(content) >= 5000 or (preset == "sunburst_cover" and kind == "post")):
            raise ValueError("Для иллюстрации нужны короткий промпт и подходящий формат.")
        ref = str(uuid.uuid4())
        request = dict(run_id=ref, content=content, kind=kind, stage="image" if preset else "text")
        if preset:
            request.update(image_preset=preset, image_index=index)
        if agent:
            request.update(agent=agent)
        with self.transaction() as db:
            db.execute("INSERT INTO jobs VALUES(?, NULL, 'queued', ?, NULL)",
                       (ref, json.dumps(request, ensure_ascii=False)))
        return ref

    def poll(self, data):
        if data.get("observe") or data.get("status") != "ready":
            return {"state": "waiting"}
        with self.transaction() as db:
            if db.execute("SELECT 1 FROM jobs WHERE state='working'").fetchone():
                return {"state": "busy"}
            row = db.execute("SELECT * FROM jobs WHERE state='queued' ORDER BY rowid LIMIT 1").fetchone()
            if not row:
                return {"state": "idle"}
            job = json.loads(row["request"])
            if job["stage"] == "image" and (data.get("images") is not True or
                    job["image_preset"] not in (data.get("image_presets") or [])):
                return {"state": "waiting"}
            ticket = str(uuid.uuid4())
            job["ticket"] = ticket
            db.execute("UPDATE jobs SET ticket=?, state='working' WHERE id=?", (ticket, row["id"]))
            return {"state": "assigned", "job": job}

    def result(self, data):
        ref, ticket = data.get("run_id"), data.get("ticket")
        if not isinstance(ref, str) or not isinstance(ticket, str):
            return 400, {"received": False}
        with self.transaction() as db:
            row = db.execute("SELECT * FROM jobs WHERE id=? AND ticket=?", (ref, ticket)).fetchone()
            if not row:
                return 409, {"received": False}
            if row["state"] != "working":
                return 200, {"received": True, "closed": True}
            key = "image" if json.loads(row["request"])["stage"] == "image" else "answer"
            if "error" in data:
                key = "error"
            if not isinstance(data.get(key), str) or not data[key]:
                return 400, {"received": False}
            result = {key: data[key]}
            for field in ("input_tokens", "output_tokens", "cached_tokens", "cache_write_tokens"):
                if type(data.get(field)) is int and data[field] >= 0:
                    result[field] = data[field]
            db.execute("UPDATE jobs SET state=?, result=? WHERE id=?",
                       ("error" if key == "error" else "done", json.dumps(result), ref))
            return 200, {"received": True}

    def cancel(self, ref):
        with self.transaction() as db:
            hit = db.execute("UPDATE jobs SET state='cancelled' WHERE id=? AND state IN ('working','queued')", (ref,))
            if not hit.rowcount:
                raise ValueError("Нет такого активного задания.")

    def get(self, ref=None):
        with self.transaction() as db:
            if ref:
                row = db.execute("SELECT * FROM jobs WHERE id=?", (ref,)).fetchone()
            else:
                row = db.execute("SELECT * FROM jobs ORDER BY rowid DESC LIMIT 1").fetchone()
        if not row:
            raise ValueError("Задание не найдено.")
        return dict(run_id=row["id"], state=row["state"], **json.loads(row["result"] or "{}"))


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, data):
        payload = json.dumps(data, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_POST(self):
        self.connection.settimeout(15)
        auth = re.fullmatch("Bearer ([0-9a-f]{64})", self.headers.get("Authorization", ""))
        queue = self.server.queue
        if not auth or not hmac.compare_digest(self.server.device, digest(auth[1])):
            return self.reply(401, {})
        if self.path not in (PREFIX + "poll", PREFIX + "result"):
            return self.reply(404, {})
        try:
            n = int(self.headers.get("Content-Length", "0"))
            if not 0 < n <= MAX_BYTES:
                return self.reply(413, {})
            data = json.loads(self.rfile.read(n))
            if not isinstance(data, dict):
                raise ValueError
            if self.path == PREFIX + "poll":
                return self.reply(200, queue.poll(data))
            return self.reply(*queue.result(data))
        except (ValueError, TypeError, RecursionError):
            return self.reply(400, {})


def server(queue, port):
    device = queue.registered()
    if not device:
        raise ValueError("Сначала выполните init.")
    httpd = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    httpd.device = device
    httpd.queue = queue
    return httpd


def demo():
    if not APP.is_file():
        raise ValueError("Сначала запустите ./scripts/build.sh")
    with tempfile.TemporaryDirectory() as temp:
        q = Queue(Path(temp) / "demo.sqlite")
        token = secrets.token_hex(32)
        q.enroll(digest(token))
        task = "Подготовить заметку об ИИ для команды"
        ref = q.add(task, agent="writer")
        print("1/3  Временная очередь запущена на 127.0.0.1", flush=True)
        with server(q, 0) as httpd:
            threading.Thread(target=httpd.serve_forever, daemon=True).start()
            try:
                subprocess.run([str(APP), "--demo", "http://127.0.0.1:" + str(httpd.server_port)],
                               input=token + "\n", text=True, timeout=25, check=True)
            finally:
                httpd.shutdown()
        result = q.get(ref)
        if result["state"] != "done" or task not in result["answer"]:
            raise ValueError("Swift не вернул ожидаемый ответ.")
        print("2/3 ", json.loads(result["answer"])["body"])
        print("3/3  Ответ принят. Демо завершено без ключа и запросов в OpenAI.")


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--db", type=Path, default=ROOT / ".state/queue.sqlite")
    cmds = cli.add_subparsers(dest="command", required=True)
    cmds.add_parser("demo")
    cmds.add_parser("init")
    serve = cmds.add_parser("serve")
    serve.add_argument("--port", type=int, default=8765)
    add = cmds.add_parser("add")
    add.add_argument("content", nargs="?", help="Можно передать текст по stdin")
    add.add_argument("--kind", choices=("reel", "post", "carousel"), default="post")
    role = add.add_mutually_exclusive_group()
    role.add_argument("--agent", choices=ROLES)
    role.add_argument("--image", choices=PRESETS)
    add.add_argument("--index", type=int, choices=range(3), default=0)
    show = cmds.add_parser("show")
    show.add_argument("id", nargs="?")
    show.add_argument("--output", type=Path, help="Сохранить JPEG без перезаписи")
    cmds.add_parser("cancel").add_argument("id")
    args = cli.parse_args()
    if args.command == "demo":
        return demo()
    q = Queue(args.db)
    if args.command == "init":
        q.enroll(sys.stdin.readline().strip())
        print("Устройство зарегистрировано.")
    elif args.command == "serve":
        with server(q, args.port) as httpd:
            print("Очередь слушает 127.0.0.1:" + str(httpd.server_port), flush=True)
            httpd.serve_forever()
    elif args.command == "add":
        print(q.add(args.content if args.content is not None else sys.stdin.read(),
                    args.kind, args.agent, args.image, args.index))
    elif args.command == "cancel":
        q.cancel(args.id)
    elif args.command == "show":
        result = q.get(args.id)
        if "image" in result:
            image = base64.b64decode(result.pop("image"), validate=True)
            result["jpeg_bytes"] = len(image)
            if args.output:
                with args.output.open("xb") as file:
                    file.write(image)
        if "answer" in result:
            try:
                result["answer"] = json.loads(result["answer"])
            except ValueError:
                pass
        print(json.dumps(result, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except (ValueError, OSError, sqlite3.Error, subprocess.SubprocessError) as error:
        sys.exit(str(error))
