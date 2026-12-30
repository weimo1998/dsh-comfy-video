# -*- coding: utf-8 -*-
"""Wrapper for `-run=pythonscript -script=<this file>` (commandlet mode).

Runs the user script named by $DSH_UE_USER_SCRIPT via runpy and reports
success/failure in a wrapper result file ($DSH_UE_WRAPPER_RESULT_FILE),
because the Python commandlet can exit 0 even when a script raised.
User scripts receive DSH_APP_ARGS_JSON / DSH_APP_ARGS_FILE / DSH_APP_RESULT_FILE.
"""
import json
import os
import runpy
import sys
import time
import traceback

MARKER = "@@RESULT@@"
STARTED = time.time()


def write_result(payload):
    text = json.dumps(payload, ensure_ascii=False, sort_keys=True, default=str)
    target = os.environ.get("DSH_UE_WRAPPER_RESULT_FILE")
    if target:
        try:
            folder = os.path.dirname(target)
            if folder and not os.path.isdir(folder):
                os.makedirs(folder)
            with open(target, "w", encoding="utf-8") as fh:
                fh.write(text)
        except Exception as exc:
            print("ue_commandlet_runner: cannot write wrapper result: %s" % exc)
    print(MARKER + " " + text)
    try:
        sys.stdout.flush()
        sys.stderr.flush()
    except Exception:
        pass


def main():
    script = os.environ.get("DSH_UE_USER_SCRIPT")
    payload = {
        "ok": False,
        "app": "ue",
        "runner": "ue_commandlet_runner.py",
        "user_script": script,
    }
    if not script or not os.path.isfile(script):
        payload["error"] = "user script not found: %r" % (script,)
        return payload
    script = os.path.abspath(script)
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
write_result(wrapper_result)
