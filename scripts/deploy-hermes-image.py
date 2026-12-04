#!/usr/bin/env python3
"""Roll out an immutable Hermes image without changing app configuration."""

import copy
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time


def updated_template(template: dict, image: str) -> dict:
    if not re.fullmatch(r"[a-z0-9.-]+/hermes-agent@sha256:[a-f0-9]{64}", image):
        raise ValueError("Expected a digest-pinned Hermes image.")
    updated = copy.deepcopy(template)
    for key, name in (("containers", "hermes"), ("initContainers", "seed-config")):
        matches = [container for container in updated.get(key, []) if container["name"] == name]
        if len(matches) != 1:
            raise ValueError(f"Expected exactly one {name} container.")
        matches[0]["image"] = image
    # Let Azure generate a new suffix instead of reusing an existing revision's name.
    updated.pop("revisionSuffix", None)
    return updated


def azure(*args: str) -> dict:
    result = subprocess.run(["az", *args, "-o", "json"], check=True, stdout=subprocess.PIPE, text=True, timeout=120)
    return json.loads(result.stdout)


def deploy(image: str, resource_group: str, app_name: str) -> None:
    app = azure("containerapp", "show", "--resource-group", resource_group, "--name", app_name)
    template = updated_template(app["properties"]["template"], image)
    with tempfile.TemporaryDirectory() as directory:
        payload = Path(directory) / "update.json"
        payload.write_text(json.dumps({"properties": {"template": template}}))
        payload.chmod(0o600)
        azure("rest", "--method", "patch", "--url",
              f"https://management.azure.com{app['id']}?api-version=2025-01-01",
              "--body", f"@{payload}")
    for attempt in range(60):
        app = azure("containerapp", "show", "--resource-group", resource_group, "--name", app_name)
        properties = app["properties"]
        ready = properties.get("latestReadyRevisionName")
        if ready and ready == properties.get("latestRevisionName"):
            revision = azure("containerapp", "revision", "show", "--resource-group", resource_group,
                             "--name", app_name, "--revision", ready)
            revision_properties = revision["properties"]
            current = revision_properties["template"]
            images_match = all(
                any(container["name"] == name and container["image"] == image for container in current.get(key, []))
                for key, name in (("containers", "hermes"), ("initContainers", "seed-config"))
            )
            if images_match and revision_properties.get("healthState") == "Healthy" and revision_properties.get("runningState") in ("Running", "RunningAtMaxScale"):
                message = f"Deployed {image} to healthy revision {ready}."
                print(message)
                if "GITHUB_STEP_SUMMARY" in os.environ:
                    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
                        summary.write(message + "\n")
                return
        print(f"Waiting for the requested image's healthy revision ({attempt + 1}/60).", flush=True)
        time.sleep(10)
    raise RuntimeError("The requested image did not reach a healthy running revision within 10 minutes.")


if __name__ == "__main__":
    deploy(os.environ["HERMES_IMAGE"], os.environ["AZURE_RESOURCE_GROUP"], os.environ["AZURE_CONTAINER_APP"])
