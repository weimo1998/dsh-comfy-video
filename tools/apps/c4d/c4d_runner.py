# -*- coding: utf-8 -*-
"""Wrapper executed by c4dpy for `c4d.ps1 run_script`.

c4dpy's own process exit code is not reliable (and the first run of
2025.3.0 can hang before any script executes), so success is reported through
a wrapper result file:

  $DSH_C4D_WRAPPER_RESULT_FILE -> {"ok": bool, "error": str, "traceback": str, ...}

The user's script path arrives in $DSH_C4D_USER_SCRIPT and runs through runpy
with __name__ == "__main__". It receives the usual DSH_APP_* variables
(DSH_APP_ARGS_JSON / DSH_APP_ARGS_FILE / DSH_APP_RESULT_FILE) and may write
its own structured result to DSH_APP_RESULT_FILE.
"""
import json
import os
import runpy
import sys
import time
import traceback

MARKER = "@@RESULT@@"
STARTED = time.time()


def write_wrapper_result(payload):
    target = os.environ.get("DSH_C4D_WRAPPER_RESULT_FILE")
    text = json.dumps(payload, ensure_ascii=False, sort_keys=True)
    if target:
        try:
            folder = os.path.dirname(target)
            if folder and not os.path.isdir(folder):
                os.makedirs(folder)
            with open(target, "w", encoding="utf-8") as fh:
                fh.write(text)
        except Exception as exc:
            print("c4d_runner: cannot write wrapper result: %s" % exc)
    print(MARKER + " " + text)
    try:
        sys.stdout.flush()
        sys.stderr.flush()
    except Exception:
        pass


def main():
    script = os.environ.get("DSH_C4D_USER_SCRIPT")
    payload = {
        "ok": False,
        "app": "c4d",
        "runner": "c4d_runner.py",
        "user_script": script,
        "wrapper_result_marker": MARKER,
    }
    if not script or not os.path.isfile(script):
        payload["error"] = "user script not found: %r" % (script,)
        return payload
    script = os.path.abspath(script)
    payload["user_script"] = script
    # Make argparse-style user scripts see a sensible argv.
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


if __name__ == "__main__":
    try:
        result = main()
    except BaseException as exc:  # pragma: no cover
        result = {
            "ok": False,
            "app": "c4d",
            "error": "%s: %s" % (type(exc).__name__, exc),
            "traceback": traceback.format_exc(),
        }
    write_wrapper_result(result)
    # No sys.exit(): c4dpy leaves cleanly when the top-level script returns.
