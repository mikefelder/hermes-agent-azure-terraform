#!/usr/bin/env python3
"""Migrate Terraform-managed model settings without resetting gateway state."""

from __future__ import annotations

import copy
import importlib.util
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
from typing import Any

if importlib.util.find_spec("hermes_yaml") is not None:
    import hermes_yaml as yaml
else:
    import yaml
    print("Using the legacy PyYAML adapter for Hermes model configuration.", file=sys.stderr)


def mapping(value: Any, label: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise ValueError(f"{label} must be a mapping")
    return value


def atomic_write(
    path: Path, text: str, metadata: os.stat_result | None = None, *, mode: int = 0o600
) -> None:
    descriptor, temporary_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    temporary_path = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "w") as temporary:
            temporary.write(text)
            temporary.flush()
            os.fchmod(descriptor, stat.S_IMODE(metadata.st_mode) if metadata else mode)
            if metadata:
                current = os.fstat(descriptor)
                if (current.st_uid, current.st_gid) != (metadata.st_uid, metadata.st_gid):
                    os.fchown(descriptor, metadata.st_uid, metadata.st_gid)
            os.fsync(descriptor)
        os.replace(temporary_path, path)
    finally:
        temporary_path.unlink(missing_ok=True)


def sync_config(home: Path, seed: dict[str, Any]) -> bool:
    desired_model = mapping(seed["model"], "Seed model")
    desired_entra = mapping(desired_model["entra"], "Seed Entra settings")
    desired_models = seed["providers"]["azure-foundry"]["models"]
    if not isinstance(desired_models, list) or not all(
        isinstance(model, str) and model for model in desired_models
    ):
        raise ValueError("Seed Foundry models must be a list of deployment names")
    desired = {"model": desired_model, "models": desired_models}
    config_path = home / "config.yaml"
    marker_path = home / ".terraform-model-config.json"
    if config_path.exists() and marker_path.exists():
        previous = mapping(json.loads(marker_path.read_text()), "Managed model marker")
        if previous == desired:
            return False

    if config_path.exists():
        original = config_path.read_text()
        metadata = config_path.stat()
        config = mapping(yaml.safe_load(original), "Existing config")
        previous_config = copy.deepcopy(config)
        model = mapping(config.setdefault("model", {}), "Existing model")
        entra = mapping(model.setdefault("entra", {}), "Existing Entra settings")
        providers = mapping(config.setdefault("providers", {}), "Existing providers")
        foundry = mapping(providers.setdefault("azure-foundry", {}), "Existing Foundry provider")
        if model.get("default") != desired_model["default"]:
            model.pop("context_length", None)
        model.update({key: value for key, value in desired_model.items() if key != "entra"})
        entra.update(desired_entra)
        foundry["models"] = copy.deepcopy(desired_models)
        write_config = config != previous_config
        if write_config:
            atomic_write(home / "config.yaml.pre-model-update", original, metadata)
    else:
        config = copy.deepcopy(seed)
        metadata = None
        write_config = True

    if write_config:
        atomic_write(
            config_path, yaml.safe_dump(config, sort_keys=False, width=2**31 - 1),
            metadata, mode=0o644,
        )
    atomic_write(marker_path, json.dumps(desired, sort_keys=True) + "\n")
    return True


if __name__ == "__main__":
    seed = mapping(yaml.safe_load(os.environ["HERMES_CONFIG_YAML"]), "Seed config")
    changed = sync_config(Path(os.environ.get("HERMES_HOME", "/opt/data")), seed)
    print("Hermes model configuration updated." if changed else "Hermes model configuration unchanged.")
