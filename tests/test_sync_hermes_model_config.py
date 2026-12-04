import copy
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "sync-hermes-model-config.py"
SPEC = importlib.util.spec_from_file_location("model_config_sync", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
SYNC = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SYNC)
yaml = SYNC.yaml

SEED = {
    "model": {
        "provider": "azure-foundry",
        "base_url": "https://example.openai.azure.com/openai/v1",
        "api_mode": "chat_completions",
        "auth_mode": "entra_id",
        "default": "gpt-6.1-sol",
        "entra": {"scope": "https://ai.azure.com/.default"},
    },
    "providers": {"azure-foundry": {"models": ["gpt-6.1-sol", "Kimi-K2.7-Code"]}},
    "database": {"journal_mode": "delete"},
    "terminal": {"backend": "local", "cwd": "."},
}


class ModelConfigSyncTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name)
        self.config_path = self.home / "config.yaml"
        self.marker_path = self.home / ".terraform-model-config.json"

    def read_config(self):
        return yaml.safe_load(self.config_path.read_text())

    def test_seeds_new_home(self):
        self.assertTrue(SYNC.sync_config(self.home, SEED))
        self.assertEqual(self.read_config(), SEED)
        self.assertEqual(stat.S_IMODE(self.config_path.stat().st_mode), 0o644)
        self.assertEqual(stat.S_IMODE(self.marker_path.stat().st_mode), 0o600)

    def test_init_container_entrypoint_migrates_then_preserves_configuration(self):
        self.config_path.write_text(yaml.safe_dump({"model": {"default": "gpt-5.5"}}))
        environment = {
            **os.environ,
            "HERMES_HOME": str(self.home),
            "HERMES_CONFIG_YAML": yaml.safe_dump(SEED),
            "PYTHONDONTWRITEBYTECODE": "1",
        }
        command = [sys.executable, "-c", SCRIPT.read_text()]
        first = subprocess.run(
            command, env=environment, text=True, capture_output=True, check=True, timeout=30
        )
        second = subprocess.run(
            command, env=environment, text=True, capture_output=True, check=True, timeout=30
        )
        self.assertIn("updated", first.stdout)
        self.assertIn("unchanged", second.stdout)
        self.assertEqual(self.read_config()["model"]["default"], "gpt-6.1-sol")

    def test_migrates_legacy_model_and_preserves_other_settings_and_metadata(self):
        config = copy.deepcopy(SEED)
        config["model"].update(default="gpt-5.5", context_length=128000, temperature=0.7)
        config["model"]["entra"]["custom_setting"] = "retained"
        config["providers"]["azure-foundry"]["custom_setting"] = "retained"
        config["providers"]["other"] = {"models": ["another-model"]}
        config["terminal"]["cwd"] = "/workspace"
        original = yaml.safe_dump(config)
        self.config_path.write_text(original)
        self.config_path.chmod(0o640)
        before = self.config_path.stat()

        self.assertTrue(SYNC.sync_config(self.home, SEED))

        updated = self.read_config()
        self.assertEqual(updated["model"]["default"], "gpt-6.1-sol")
        self.assertNotIn("context_length", updated["model"])
        self.assertEqual(updated["model"]["temperature"], 0.7)
        self.assertEqual(updated["model"]["entra"]["custom_setting"], "retained")
        self.assertEqual(updated["providers"]["azure-foundry"]["custom_setting"], "retained")
        self.assertEqual(updated["providers"]["other"], config["providers"]["other"])
        self.assertEqual(updated["terminal"], config["terminal"])
        self.assertEqual(updated["database"], config["database"])
        self.assertEqual((self.home / "config.yaml.pre-model-update").read_text(), original)
        after = self.config_path.stat()
        self.assertEqual((after.st_mode, after.st_uid, after.st_gid),
                         (before.st_mode, before.st_uid, before.st_gid))

    def test_restart_preserves_runtime_model_selection_and_config_bytes(self):
        SYNC.sync_config(self.home, SEED)
        config = self.read_config()
        config["model"].update(default="Kimi-K2.7-Code", context_length=262144)
        text = yaml.safe_dump(config)
        self.config_path.write_text(text)

        self.assertFalse(SYNC.sync_config(self.home, SEED))
        self.assertEqual(self.config_path.read_text(), text)
        self.assertFalse((self.home / "config.yaml.pre-model-update").exists())

    def test_migration_preserves_long_escaped_paths_and_boolean_like_strings(self):
        config = copy.deepcopy(SEED)
        config["model"]["default"] = "gpt-5.5"
        config["custom"] = {
            "path": "C:\\" + "Long Directory\\" * 40,
            "toggle": "off",
            "enabled": True,
        }
        self.config_path.write_text(yaml.safe_dump(config, width=2**31 - 1))
        SYNC.sync_config(self.home, SEED)
        self.assertEqual(self.read_config()["custom"], config["custom"])

    def test_next_model_change_runs_migration_again(self):
        SYNC.sync_config(self.home, SEED)
        next_seed = copy.deepcopy(SEED)
        next_seed["model"]["default"] = "next-model"
        next_seed["providers"]["azure-foundry"]["models"][0] = "next-model"

        self.assertTrue(SYNC.sync_config(self.home, next_seed))
        self.assertEqual(self.read_config()["model"]["default"], "next-model")
        self.assertEqual(json.loads(self.marker_path.read_text())["model"], next_seed["model"])

    def test_missing_config_is_reseeded_even_with_an_existing_marker(self):
        SYNC.sync_config(self.home, SEED)
        self.config_path.unlink()
        self.assertTrue(SYNC.sync_config(self.home, SEED))
        self.assertEqual(self.read_config(), SEED)

    def test_invalid_existing_config_is_not_overwritten(self):
        for text in ("model: [not, a, mapping]\n", "[]\n", "model: [broken\n"):
            with self.subTest(text=text):
                self.config_path.write_text(text)
                with self.assertRaises((ValueError, yaml.YAMLError)):
                    SYNC.sync_config(self.home, SEED)
                self.assertEqual(self.config_path.read_text(), text)
                self.assertFalse(self.marker_path.exists())

    def test_invalid_marker_fails_explicitly(self):
        SYNC.sync_config(self.home, SEED)
        original = self.config_path.read_text()
        self.marker_path.write_text("invalid-json")
        with self.assertRaises(json.JSONDecodeError):
            SYNC.sync_config(self.home, SEED)
        self.assertEqual(self.config_path.read_text(), original)

    def test_failed_config_replace_keeps_original_and_does_not_write_marker(self):
        original = yaml.safe_dump({**SEED, "model": {"default": "gpt-5.5"}})
        self.config_path.write_text(original)
        replace = SYNC.os.replace

        def fail_config_replace(source, destination):
            if destination == self.config_path:
                raise OSError("Simulated write failure")
            return replace(source, destination)

        with patch.object(SYNC.os, "replace", side_effect=fail_config_replace):
            with self.assertRaisesRegex(OSError, "Simulated write failure"):
                SYNC.sync_config(self.home, SEED)

        self.assertEqual(self.config_path.read_text(), original)
        self.assertFalse(self.marker_path.exists())
        self.assertEqual((self.home / "config.yaml.pre-model-update").read_text(), original)
        self.assertFalse(any(path.name.startswith(".config.yaml.") for path in self.home.iterdir()))

    def test_marker_write_failure_can_retry_without_losing_original_backup(self):
        original = yaml.safe_dump({**SEED, "model": {"default": "gpt-5.5"}})
        self.config_path.write_text(original)
        replace = SYNC.os.replace

        def fail_marker_replace(source, destination):
            if destination == self.marker_path:
                raise OSError("Simulated marker failure")
            return replace(source, destination)

        with patch.object(SYNC.os, "replace", side_effect=fail_marker_replace):
            with self.assertRaisesRegex(OSError, "Simulated marker failure"):
                SYNC.sync_config(self.home, SEED)

        self.assertFalse(self.marker_path.exists())
        self.assertTrue(SYNC.sync_config(self.home, SEED))
        self.assertEqual((self.home / "config.yaml.pre-model-update").read_text(), original)
        self.assertEqual(self.read_config()["model"]["default"], "gpt-6.1-sol")


if __name__ == "__main__":
    unittest.main()
