import concurrent.futures
import http.client
import json
from pathlib import Path
import secrets
import tempfile
import threading
import unittest

from example.queue_server import PREFIX, Queue, digest, server

READY = {"status": "ready", "images": False}


class QueueTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.db = Path(temp.name) / "q.sqlite"
        self.q = Queue(self.db)
        self.token = secrets.token_hex(32)
        self.q.enroll(digest(self.token))

    def test_digest_only(self):
        self.assertNotIn(self.token.encode(), self.db.read_bytes())
        self.q.enroll(digest(self.token))
        with self.assertRaises(ValueError):
            self.q.enroll(digest(secrets.token_hex(32)))
        with self.assertRaises(ValueError):
            self.q.enroll("not a digest")

    def test_http(self):
        with server(self.q, 0) as httpd:
            threading.Thread(target=httpd.serve_forever, daemon=True).start()

            def post(path, payload, token="wrong"):
                connection = http.client.HTTPConnection(*httpd.server_address, timeout=5)
                try:
                    connection.request("POST", PREFIX + path, json.dumps(payload),
                                       {"Authorization": "Bearer " + token})
                    response = connection.getresponse()
                    return response.status, json.loads(response.read())
                finally:
                    connection.close()

            try:
                self.assertEqual(post("poll", READY)[0], 401)
                self.assertEqual(post("poll", READY, secrets.token_hex(32))[0], 401)
                self.assertEqual(post("poll", [], self.token)[0], 400)
                self.assertEqual(post("add", READY, self.token)[0], 404)
                ref = self.q.add("Проверка")
                code, msg = post("poll", READY, self.token)
                self.assertEqual(code, 200)
                self.assertEqual(msg["job"]["run_id"], ref)
                result = dict(run_id=ref, ticket=msg["job"]["ticket"], answer="ответ")
                self.assertEqual(post("result", result)[0], 401)
                self.assertEqual(post("result", result, self.token)[0], 200)
                self.assertTrue(post("result", result, self.token)[1]["closed"])
                self.assertEqual(self.q.get(ref)["answer"], "ответ")
            finally:
                httpd.shutdown()

    def test_no_concurrent_assignment(self):
        self.q.add("one")
        self.q.add("two")
        self.assertNotIn("job", self.q.poll({"status": "no_key"}))
        self.assertNotIn("job", self.q.poll(dict(READY, observe=True)))
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            states = [x["state"] for x in pool.map(self.q.poll, [READY] * 6)]
        self.assertEqual(states.count("assigned"), 1)
        self.assertEqual(states.count("busy"), 5)

    def test_lost_ack_and_restart(self):
        ref = self.q.add("текст")
        job = self.q.poll(READY)["job"]
        self.assertEqual(Queue(self.db).poll(READY)["state"], "busy")
        body = dict(run_id=ref, ticket=job["ticket"], answer="original", extra="omit")
        self.assertEqual(self.q.result(dict(body, ticket="mismatch"))[0], 409)
        self.assertEqual(self.q.result(body)[0], 200)
        after = Queue(self.db)
        self.assertTrue(after.result(dict(body, answer="duplicate"))[1]["closed"])
        self.assertEqual(after.get(ref), dict(run_id=ref, state="done", answer="original"))
        self.assertEqual(after.poll(READY)["state"], "idle")

    def test_images(self):
        with self.assertRaises(ValueError):
            self.q.add("test", preset="sunburst_cover")
        ref = self.q.add("test", kind="carousel", preset="sunburst_cover", index=2)
        self.assertEqual(self.q.poll(READY)["state"], "waiting")
        job = self.q.poll(dict(READY, images=True, image_presets=["sunburst_cover"]))["job"]
        self.assertEqual(job["image_index"], 2)
        self.assertEqual(self.q.result(dict(run_id=ref, ticket=job["ticket"], answer="x"))[0], 400)
        self.assertEqual(self.q.result(dict(run_id=ref, ticket=job["ticket"], image="/9j/"))[0], 200)
        self.assertEqual(self.q.get()["image"], "/9j/")

    def test_network_and_cancel(self):
        for cancel in [False, True]:
            ref = self.q.add("тест")
            job = self.q.poll(READY)["job"]
            if cancel:
                self.q.cancel(ref)
            self.q.result(dict(run_id=ref, ticket=job["ticket"], error="network"))
            self.assertEqual(self.q.get(ref)["state"], "cancelled" if cancel else "error")
            self.assertNotIn("job", self.q.poll(READY))

    def test_input_limits(self):
        for value in ["  ", "ф" * 16001]:
            with self.assertRaises(ValueError):
                self.q.add(value)


if __name__ == "__main__":
    unittest.main()
