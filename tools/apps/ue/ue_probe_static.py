# -*- coding: utf-8 -*-
"""Static Unreal Engine probe (host Python, does not launch the editor).

Usage: python ue_probe_static.py --root "C:\\Program Files\\Epic Games\\UE_5.9"
Prints one JSON object on stdout. Parses Build.version and the .uplugin files
of the plugins needed by the adapter.
"""
import argparse
import json
import os
import re
import subprocess
import sys

REQUIRED_PLUGINS = [
    "PythonScriptPlugin",
    "EditorScriptingUtilities",
    "SequencerScripting",
    "MovieRenderPipeline",
]


def load_jsonc(path):
    with open(path, "r", encoding="utf-8-sig") as fh:
        text = fh.read()
    # Strip a UTF-8 BOM, // comments and trailing commas (uplugin files use them).
    text = text.lstrip("\ufeff")
    text = re.sub(r"(?m)^\s*//.*$", "", text)
    previous = None
    while previous != text:
        previous = text
        text = re.sub(r",(\s*[}\]])", r"\1", text)
    return json.loads(text)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--project", default="")
    args = ap.parse_args()

    root = os.path.abspath(args.root)
    result = {
        "ok": False,
        "app": "ue",
        "mode": "static",
        "root": root,
        "launched": False,
    }
    try:
        version_file = os.path.join(root, "Engine", "Build", "Build.version")
        result["engine_version_file"] = version_file
        if os.path.isfile(version_file):
            build = load_jsonc(version_file)
            result["build_version"] = build
            result["version"] = "%s.%s.%s" % (
                build.get("MajorVersion"),
                build.get("MinorVersion"),
                build.get("PatchVersion"),
            )
        binaries = {}
        for name in ("UnrealEditor.exe", "UnrealEditor-Cmd.exe"):
            path = os.path.join(root, "Engine", "Binaries", "Win64", name)
            binaries[name] = {"path": path, "exists": os.path.isfile(path)}
        result["binaries"] = binaries

        python_candidates = [
            os.path.join(root, "Engine", "Binaries", "ThirdParty", "Python3", "Win64", "python.exe"),
        ]
        python_root = os.path.join(root, "Engine", "Binaries", "ThirdParty", "Python3")
        if os.path.isdir(python_root):
            for entry in sorted(os.listdir(python_root)):
                python_candidates.append(os.path.join(python_root, entry, "Win64", "python.exe"))
        python_exe = next((p for p in python_candidates if os.path.isfile(p)), python_candidates[0])
        if os.path.isfile(python_exe):
            result["embedded_python_exe"] = python_exe
            try:
                proc = subprocess.run(
                    [python_exe, "--version"], capture_output=True, text=True, timeout=20
                )
                result["embedded_python_version"] = (proc.stdout or proc.stderr).strip()
            except Exception as exc:
                result["embedded_python_error"] = str(exc)

        plugins_dir = os.path.join(root, "Engine", "Plugins")
        found = {}
        index = {}
        if os.path.isdir(plugins_dir):
            for current, _dirs, files in os.walk(plugins_dir):
                for filename in files:
                    if filename.endswith(".uplugin"):
                        name = filename[: -len(".uplugin")]
                        if name in REQUIRED_PLUGINS:
                            index[name] = os.path.join(current, filename)
        for name in REQUIRED_PLUGINS:
            entry = {"found": False, "enabled_by_default": None, "path": None}
            path = index.get(name)
            if path:
                entry["found"] = True
                entry["path"] = path
                try:
                    data = load_jsonc(path)
                    entry["enabled_by_default"] = bool(data.get("EnabledByDefault"))
                    entry["friendly_name"] = data.get("FriendlyName")
                except Exception as exc:
                    entry["parse_error"] = str(exc)
            found[name] = entry
        result["plugins"] = found
        result["plugins_found"] = all(v["found"] for v in found.values())

        if args.project:
            project = os.path.abspath(args.project)
            result["project"] = project
            if os.path.isfile(project):
                try:
                    data = load_jsonc(project)
                    enabled = {p.get("Name"): bool(p.get("Enabled")) for p in data.get("Plugins", [])}
                    result["project_plugins_enabled"] = {n: enabled.get(n, False) for n in REQUIRED_PLUGINS}
                except Exception as exc:
                    result["project_parse_error"] = str(exc)
            else:
                result["project_error"] = "project file not found"

        result["ok"] = bool(
            result.get("version")
            and binaries["UnrealEditor-Cmd.exe"]["exists"]
            and result["plugins_found"]
        )
    except Exception as exc:
        result["ok"] = False
        result["error"] = "%s: %s" % (type(exc).__name__, exc)
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
