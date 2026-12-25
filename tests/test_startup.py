"""Exercise the actual Flask startup and request hooks without production settings."""
import os
from pathlib import Path
import runpy
import secrets
import unittest
from unittest.mock import patch


def load_app(**settings):
    env = {"DATABASE_URL": "sqlite:///:memory:", **settings}
    with patch.dict(os.environ, env, clear=True):
        return runpy.run_path(str(Path(__file__).resolve().parents[1] / "app.py"), run_name="app")


class StartupTests(unittest.TestCase):
    def test_production_requires_secret(self):
        for settings in ({"RENDER": "true"}, {"RENDER_SERVICE_ID": "test", "SECRET_KEY": "x" * 16},
                         {"DATABASE_URL": "postgresql://example.invalid/test", "SECRET_KEY": " " * 32}):
            with self.assertRaisesRegex(RuntimeError, "SECRET_KEY"):
                load_app(**settings)
        key = secrets.token_urlsafe(32)
        self.assertTrue(load_app(RENDER="true", SECRET_KEY=key)["app"].secret_key == key)

    def test_local_secret_is_ephemeral(self):
        first = load_app()["app"].secret_key
        self.assertGreaterEqual(len(first), 32)
        self.assertTrue(first != load_app()["app"].secret_key)

    def test_first_request_keeps_historical_names(self):
        module = load_app()
        app, db = module["app"], module["db"]
        app.testing = True
        with app.app_context():
            self.assertEqual(str(db.engine.url), "sqlite:///:memory:")
            self.addCleanup(db.engine.dispose)
            db.create_all()
            name = "Lat pull down"
            db.session.add(module["User"](id=1, email="gym@example.invalid", password_hash="dummy"))
            for model in ("Workout", "FavoriteExercise"):
                db.session.add(module[model](user_id=1, exercise=name))
            db.session.commit()
            self.assertEqual(app.test_client().get("/login").status_code, 200)
            db.session.expire_all()
            for model in ("Workout", "FavoriteExercise"):
                self.assertEqual(module[model].query.one().exercise, name)
            self.assertIn("Lat pull down – široký úchop", module["SILOVE_CVIKY"])
            self.assertIn("Lat pull down – úzký neutrální úchop", module["SILOVE_CVIKY"])
