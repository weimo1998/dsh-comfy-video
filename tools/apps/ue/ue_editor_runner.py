# -*- coding: utf-8 -*-
"""Bootstrap script for Unreal editor automation (`-ExecutePythonScript=`).

UnrealEditor-Cmd.exe <project> -ExecutePythonScript=<this file> -unattended ...
The real script comes from $DSH_UE_USER_SCRIPT and runs via runpy with
__name__ == "__main__". A wrapper result is written to
$DSH_UE_WRAPPER_RESULT_FILE. Afterwards the editor is asked to quit unless
$DSH_UE_KEEP_EDITOR_OPEN=1 (used by the MRQ renderer, which quits from its
own async completion callback).

User scripts receive DSH_APP_ARGS_JSON / DSH_APP_ARGS_FILE / DSH_APP_RESULT_FILE.
"""
import json
import os
import runpy
import sys
import time
import traceback

import unreal

MARKER = "@@RESULT@@"
STARTED = time.time()


def write_json(path, payload):
    if not path:
        return
    try:
        folder = os.path.dirname(path)
        if folder and not os.path.isdir(folder):
            os.makedirs(folder)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(payload, ensure_ascii=False, sort_keys=True, default=str))
    except Exception as exc:
        print("ue_editor_runner: cannot write %s: %s" % (path, exc))


def main():
    user_script = os.environ.get("DSH_UE_USER_SCRIPT")
    payload = {
        "ok": False,
        "app": "ue",
        "runner": "ue_editor_runner.py",
        "user_script": user_script,
        "keep_editor_open": os.environ.get("DSH_UE_KEEP_EDITOR_OPEN") == "1",
    }
    if not user_script or not os.path.isfile(user_script):
        payload["error"] = "user script not found: %r" % (user_script,)
        return payload
    script = os.path.abspath(user_script)
    payload["user_script"] = script
    saved_argv = list(sys.argv)
    sys.argv = [script]
    try:
        runpy.run_path(script, run_name="__main__")
        payload["ok"] = True
    except SystemExit as exc:
        code = exc.code
        payload["system_exit"] = repr(code)
        payload["ok"] = code is None or code == 0
        if not payload["ok"]:
            payload["error"] = "user script called sys.exit(%r)" % (code,)
    except BaseException as exc:
        payload["ok"] = False
        payload["error"] = "%s: %s" % (type(exc).__name__, exc)
        payload["traceback"] = traceback.format_exc()
    finally:
        sys.argv = saved_argv
    payload["seconds"] = round(time.time() - STARTED, 3)
    return payload


try:
    wrapper_result = main()
except BaseException as exc:  # pragma: no cover
    wrapper_result = {
        "ok": False,
        "app": "ue",
        "error": "%s: %s" % (type(exc).__name__, exc),
        "traceback": traceback.format_exc(),
    }
write_json(os.environ.get("DSH_UE_WRAPPER_RESULT_FILE"), wrapper_result)
print(MARKER + " " + json.dumps(wrapper_result, ensure_ascii=False, sort_keys=True, default=str))
try:
    sys.stdout.flush()
except Exception:
    pass

if not wrapper_result.get("keep_editor_open"):
    try:
        unreal.SystemLibrary.quit_editor()
    except Exception as exc:
        print("ue_editor_runner: quit_editor failed: %s" % exc)
