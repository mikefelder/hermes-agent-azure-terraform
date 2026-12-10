import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "deploy-hermes-image.py"
SPEC = importlib.util.spec_from_file_location("deployment", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class DeploymentTemplateTests(unittest.TestCase):
    def test_updates_runtime_and_init_images_without_changing_other_configuration(self):
        template = {
            "containers": [
                {"name": "hermes", "image": "old", "env": [{"name": "AUTH", "secretRef": "auth"}]},
                {"name": "tailscale", "image": "tailscale"},
            ],
            "initContainers": [{"name": "seed-config", "image": "old", "args": ["keep"]}],
            "volumes": [{"name": "data"}],
            "revisionSuffix": "old-revision",
            "scale": {"minReplicas": 1, "maxReplicas": 1},
        }
        image = "example.azurecr.io/hermes-agent@sha256:" + "a" * 64
        updated = MODULE.updated_template(template, image)
        self.assertEqual(updated["containers"][0]["image"], image)
        self.assertEqual(updated["initContainers"][0]["image"], image)
        self.assertEqual(updated["containers"][1], template["containers"][1])
        self.assertEqual(updated["containers"][0]["env"], template["containers"][0]["env"])
        self.assertEqual(updated["initContainers"][0]["args"], ["keep"])
        self.assertEqual(updated["volumes"], template["volumes"])
        self.assertEqual(updated["scale"], template["scale"])
        self.assertNotIn("revisionSuffix", updated)
        self.assertEqual(template["containers"][0]["image"], "old")

    def test_rejects_unpinned_images_and_unexpected_container_layouts(self):
        template = {"containers": [{"name": "hermes", "image": "old"}], "initContainers": []}
        with self.assertRaises(ValueError):
            MODULE.updated_template(template, "example.azurecr.io/hermes-agent:latest")
        with self.assertRaisesRegex(ValueError, "seed-config"):
            MODULE.updated_template(template, "example.azurecr.io/hermes-agent@sha256:" + "a" * 64)

    def test_old_healthy_revision_is_not_accepted_as_a_successful_deployment(self):
        image = "example.azurecr.io/hermes-agent@sha256:" + "a" * 64
        old_template = {
            "containers": [{"name": "hermes", "image": "old"}],
            "initContainers": [{"name": "seed-config", "image": "old"}],
        }
        old_app = {"id": "/subscriptions/example/app", "properties": {
            "template": old_template, "latestRevisionName": "old", "latestReadyRevisionName": "old",
        }}
        new_app = {"properties": {"latestRevisionName": "new", "latestReadyRevisionName": "new"}}
        old_revision = {"properties": {"template": old_template, "healthState": "Healthy", "runningState": "Running"}}
        new_revision = {"properties": {
            "template": MODULE.updated_template(old_template, image), "healthState": "Healthy", "runningState": "RunningAtMaxScale",
        }}
        with patch.object(MODULE, "azure", side_effect=[old_app, {}, old_app, old_revision, new_app, new_revision]) as azure:
            with patch.object(MODULE.time, "sleep") as sleep:
                MODULE.deploy(image, "rg-hermes", "hermes-app")
        self.assertEqual(azure.call_count, 6)
        sleep.assert_called_once_with(10)
