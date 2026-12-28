"""Exercise Flask routes against a fresh in-memory DB. No HTTP sender or scheduler."""
import json
import uuid
from unittest import TestCase
from unittest.mock import patch
from test_startup import load_app


class RestTests(TestCase):
    def setUp(self):
        module = load_app(GYM_REST_ENABLED="1")
        self.app, self.db = module["app"], module["db"]
        self.app.config.update(TESTING=True, PUSH_PUBLIC_KEY="dummy")
        self.Timer, self.Sub, self.Workout = (module[n] for n in ("RestTimer", "PushSubscription", "Workout"))
        with self.app.app_context():
            self.assertEqual(str(self.db.engine.url), "sqlite:///:memory:")
            self.addCleanup(self.db.engine.dispose)
            self.db.create_all()
            for user in (1, 2):
                self.db.session.add(module["User"](id=user, email=str(user), password_hash="dummy"))
            self.db.session.commit()
        self.client, self.headers = self.login(1)
        self.sub = dict(endpoint="https://web.push.apple.com/example",
                        keys=dict(auth="a"*22, p256dh="b"*87))
        self.assertEqual(self.client.post("/api/push/subscribe", headers=self.headers,
                                         json=self.sub).status_code, 204)
        self.binding = self.post("enable", self.sub).json["binding"]

    def login(self, uid):
        client = self.app.test_client()
        with client.session_transaction() as s:
            s["_user_id"] = str(uid)
        headers = {"X-Gym-Push": "1", "X-Requested-With": "XMLHttpRequest"}
        headers["X-CSRF-Token"] = client.post("/api/push/csrf", headers=headers).json["token"]
        return client, headers

    def post(self, action, data):
        return self.client.post("/api/timer/" + action, json=data, headers=self.headers)

    def plan(self, revision, delay=120000):
        return dict(command=str(uuid.uuid4()), action="start", binding=self.binding,
                    revision=revision, remaining_ms=delay)

    def workout(self, plan, replay=False):
        headers = dict(self.headers)
        if replay:
            headers["X-Gym-Replay"] = "1"
        return self.client.post("/zadat", headers=headers, data=dict(
            exercise="Benchpress", weight="12.5", reps="8", gym_owner="1",
            gym_command=plan["command"], gym_rest=json.dumps(plan)))

    def test_revision_and_replay(self):
        plan = self.plan(1)
        first = self.post("start", plan).json
        self.assertEqual(first["end"] - first["server_ms"], 120000)
        self.assertEqual(self.post("start", plan).json["end"], first["end"])
        self.assertEqual(self.post("adjust", self.plan(1)).status_code, 409)
        for rev, delay in [(2, 135000), (3, 120000)]:
            adjusted = self.post("adjust", self.plan(rev, delay)).json
            self.assertEqual(adjusted["end"] - adjusted["server_ms"], delay)
        self.assertEqual(self.post("stop", self.plan(4)).json["status"], "cancelled")
        self.assertEqual(self.post("start", plan).status_code, 409)
        self.assertEqual(self.post("start", self.plan(5)).json["status"], "pending")
        self.assertEqual(self.post("disable", self.plan(6)).json["status"], "disabled")
        self.assertEqual(self.post("start", self.plan(7)).status_code, 403)

    def test_timer_csrf(self):
        plan = self.plan(1)
        for supplied in (None, "", "wrong-token"):
            with self.subTest(supplied=supplied):
                headers = {"X-Gym-Push": "1"}
                if supplied is not None:
                    headers["X-CSRF-Token"] = supplied
                self.assertEqual(self.client.post("/api/timer/start", headers=headers,
                                                  json=plan).status_code, 403)
        self.assertEqual(self.post("status", plan).json["revision"], 0)
        self.assertEqual(self.post("start", plan).json["status"], "pending")
        with self.client.session_transaction() as session:
            session.pop("push_csrf")
        for headers in ({"X-Gym-Push": "1"}, {"X-Gym-Push": "1", "X-CSRF-Token": ""}, self.headers):
            self.assertEqual(self.client.post("/api/timer/stop", headers=headers,
                                              json=self.plan(2)).status_code, 403)

    def test_decimal_history_and_offline_replay_without_csrf(self):
        day = "2026-12-28"
        for rev, value in enumerate(("12,5", "17.75"), 1):
            plan = self.plan(rev)
            data = dict(date=day, exercise="Benchpress", weight=value, reps="8",
                        gym_owner="1", gym_command=plan["command"], gym_rest=json.dumps(plan))
            headers = {"X-Requested-With": "XMLHttpRequest", "X-Gym-Replay": "1"}
            result = self.client.post("/zadat", headers=headers, data=data)
            self.assertTrue(result.json["ok"])
            self.assertIsNone(result.json["timer"])
            self.assertTrue(self.client.post("/zadat", headers=headers, data=data).json["duplicate"])
        self.assertEqual(self.post("status", plan).json["revision"], 0)
        with self.app.app_context():
            self.assertEqual(sorted(w.weight for w in self.Workout.query.all()), [12.5, 17.75])
        self.assertIn(day, self.client.get("/historie").get_data(as_text=True))
        for path in ("/historie/den/" + day, "/historie/cvik/Benchpress", "/historie/vse"):
            response = self.client.get(path)
            self.assertEqual(response.status_code, 200)
            html = response.get_data(as_text=True).replace(",", ".")
            self.assertIn("12.5", html)
            self.assertIn("17.75", html)
        other, _ = self.login(2)
        self.assertNotIn("/historie/den/" + day, other.get("/historie").get_data(as_text=True))

    def test_worker_distribution(self):
        response = self.client.get("/service-worker.js")
        self.addCleanup(response.close)
        self.assertEqual(response.status_code, 200)
        self.assertIn("no-store", response.headers["Cache-Control"])
        self.assertIn('CACHE_VERSION = "v12-rest"', response.get_data(as_text=True))
        self.assertIn('register("/service-worker.js"', self.client.get("/zadat").get_data(as_text=True))

    def test_security(self):
        self.assertEqual(self.client.post("/api/timer/start", json=self.plan(1)).status_code, 403)
        for delay in (-1, 3600001, True):
            self.assertEqual(self.post("start", self.plan(1, delay)).status_code, 400)
        for uid in (1, 2):
            other, headers = self.login(uid)
            self.assertEqual(other.post("/api/timer/stop", headers=headers, json=self.plan(2)).status_code, 403)
            if uid == 2:
                self.assertEqual(other.post("/api/timer/enable", headers=headers, json=self.sub).status_code, 404)
                with other.session_transaction() as session:
                    session["rest_binding"] = self.binding
                self.assertEqual(other.post("/api/timer/status", headers=headers, json=self.plan(3)).status_code, 404)

    def test_saved_once(self):
        plan = self.plan(1)
        self.assertEqual(self.workout(plan).json["timer"]["status"], "pending")
        self.post("stop", self.plan(2))
        self.assertTrue(self.workout(plan, replay=True).json["duplicate"])
        self.assertEqual(self.post("status", plan).json["status"], "cancelled")
        with self.app.app_context():
            self.assertEqual(self.Workout.query.count(), 1)

    def test_offline_history(self):
        for rev in range(1, 4):
            self.assertIsNone(self.workout(self.plan(rev), replay=True).json["timer"])
        self.assertEqual(self.post("status", self.plan(4)).json["revision"], 0)

    def test_scheduler_failure(self):
        plan = self.plan(1)
        with patch.dict(self.app.view_functions["rest_api"].__wrapped__.__globals__,
                        rest_sync=lambda: (_ for _ in ()).throw(RuntimeError())):
            result = self.workout(plan).json
        self.assertTrue(result["ok"])
        self.assertIsNone(result["timer"])
        self.assertTrue(self.workout(plan).json["duplicate"])
        with self.app.app_context():
            self.assertEqual(self.Workout.query.count(), 1)
            self.assertEqual(self.Timer.query.one().revision, 0)

    def test_restart_invalidates_delivery(self):
        self.post("start", self.plan(1))
        with self.app.app_context():
            timer = self.Timer.query.one()
            timer.status, timer.dispatch_id = "queued", str(uuid.uuid4())
            self.db.session.commit()
        self.post("start", self.plan(2))
        with self.app.app_context():
            self.assertIsNone(self.Timer.query.one().dispatch_id)
        self.client.get("/logout")
        with self.app.app_context():
            self.assertEqual(self.Timer.query.one().status, "disabled")
            self.assertEqual(self.Sub.query.count(), 1)

    def test_unsubscribe_and_expired(self):
        response = self.post("start", dict(self.plan(1), end=1))
        self.assertEqual(response.json["status"], "expired")
        self.assertEqual(self.client.post("/api/push/unsubscribe", json=self.sub).status_code, 403)
        other, headers = self.login(2)
        self.assertEqual(other.post("/api/push/unsubscribe", headers=headers, json=self.sub).status_code, 404)
        self.assertEqual(self.client.post("/api/push/unsubscribe", headers=self.headers,
                                         json=self.sub).status_code, 204)
        self.assertEqual(self.post("start", self.plan(2)).status_code, 403)
