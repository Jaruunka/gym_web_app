"""Push authorization tests. Only isolated, in-memory tables and a fake HTTP sender."""
import unittest
from unittest.mock import patch

from flask import Flask
import app as gym


class PushTests(unittest.TestCase):
    def setUp(self):
        app = Flask(__name__)
        app.config.update(TESTING=True, SECRET_KEY="test",
                          SQLALCHEMY_DATABASE_URI="sqlite:///:memory:")
        gym.db.init_app(app)
        gym.login_manager.init_app(app)
        app.add_url_rule("/login", "login", lambda: "")
        for path in ("subscribe", "test", "csrf"):
            app.add_url_rule("/api/push/" + path, path,
                             gym.push_csrf if path == "csrf" else gym.register_push,
                             methods=["POST"])
        with app.app_context():
            self.addCleanup(gym.db.engine.dispose)
            gym.User.__table__.create(gym.db.engine)
            gym.PushSubscription.__table__.create(gym.db.engine)
            for uid in (1, 2):
                gym.db.session.add(gym.User(id=uid, email=str(uid), password_hash="test"))
            gym.db.session.commit()
        self.app = app
        self.enterContext(patch.dict(gym.app.config, PUSH_PUBLIC_KEY="test"))
        self.enterContext(patch.object(gym, "push_url", "https://example.invalid/test"))
        self.enterContext(patch.object(gym, "push_token", "mock"))
        self.send = self.enterContext(patch.object(gym, "urlopen"))
        self.send.return_value.__enter__.return_value.status = 202
        self.client, self.headers = self.login(1)
        self.data = {"endpoint": "https://web.push.apple.com/fake",
                     "keys": {"auth": "a" * 22, "p256dh": "b" * 87}}

    def login(self, uid):
        client = self.app.test_client()
        with client.session_transaction() as session:
            session["_user_id"] = str(uid)
        headers = {"X-Gym-Push": "1"}
        response = client.post("/api/push/csrf", headers=headers)
        headers["X-CSRF-Token"] = response.json["token"]
        return client, headers

    def post(self, path, expected):
        response = self.client.post("/api/push/" + path, json=self.data, headers=self.headers)
        self.assertEqual(response.status_code, expected)

    def test_csrf(self):
        for path in ("subscribe", "test"):
            url = "/api/push/" + path
            self.assertEqual(self.app.test_client().post(url).status_code, 302)
            for headers in ({}, {"X-Gym-Push": "1"}, self.login(2)[1]):
                self.assertEqual(self.client.post(url, json=self.data, headers=headers).status_code, 403)
        self.send.assert_not_called()

    def test_ownership(self):
        self.post("test", 404)
        self.post("subscribe", 204)
        self.client, self.headers = self.login(2)
        self.post("test", 404)
        self.post("subscribe", 409)
        self.send.assert_not_called()

    def test_throttle_across_sessions_and_devices(self):
        self.post("subscribe", 204)
        self.post("test", 202)
        self.client, self.headers = self.login(1)
        self.data["endpoint"] += "2"
        self.post("subscribe", 204)
        self.post("test", 429)
        self.send.assert_called_once()

    def test_failed_attempt(self):
        self.post("subscribe", 204)
        self.send.side_effect = TimeoutError()
        self.post("test", 502)
        self.post("test", 429)

    def test_subscription_limit_and_host(self):
        for _ in range(5):
            self.post("subscribe", 204)
            self.data["endpoint"] += "x"
        self.post("subscribe", 409)
        self.data["endpoint"] = "https://example.invalid/path"
        self.post("subscribe", 400)
        self.send.assert_not_called()
