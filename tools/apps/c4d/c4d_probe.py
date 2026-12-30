#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Probe script executed INSIDE Cinema 4D's Python (c4dpy).

Writes a single JSON object to the file named by the DSH_APP_RESULT_FILE
environment variable and also prints it on a line prefixed with @@RESULT@@.
"""
from __future__ import print_function

import json
import os
import platform
import sys
import time

MARKER = "@@RESULT@@"


def emit(payload):
    text = json.dumps(payload, ensure_ascii=False, sort_keys=True)
    target = os.environ.get("DSH_APP_RESULT_FILE")
    if target:
        try:
            folder = os.path.dirname(target)
            if folder and not os.path.isdir(folder):
                os.makedirs(folder)
            with open(target, "w", encoding="utf-8") as fh:
                fh.write(text)
        except Exception as exc:  # pragma: no cover
            print("probe: cannot write result file: %s" % exc)
    print(MARKER + " " + text)
    sys.stdout.flush()


def main():
    started = time.time()
    payload = {
        "ok": False,
        "app": "c4d",
        "probe": "c4dpy",
        "host_python": platform.python_version(),
    }
    try:
        import c4d
        payload["c4d_version"] = c4d.GetC4DVersion()
        payload["c4d_version_string"] = "%s.%s.%s" % (
            payload["c4d_version"] // 10000,
            (payload["c4d_version"] // 100) % 100,
            payload["c4d_version"] % 100,
        )
        payload["python_version"] = platform.python_version()
        payload["ok"] = True

        # Which optional paths/constants exist in this build.
        paths = {}
        for name in (
            "C4D_PATH_PREFS",
            "C4D_PATH_RESOURCE",
            "C4D_PATH_STARTUPEXE",
            "C4D_PATH_LIBRARY",
            "C4D_PATH_LIBRARY_USER",
        ):
            const = getattr(c4d, name, None)
            if const is None:
                continue
            try:
                paths[name] = c4d.storage.GeGetC4DPath(const)
            except Exception as exc:
                paths[name] = "error: %s" % exc
        payload["paths"] = paths

        # Licensing probe: Maxon exposes License.GetLicenseType() in recent versions.
        license_info = {}
        try:
            import c4d.modules
            lic = getattr(c4d, "License", None) or getattr(
                getattr(c4d.modules, "license", None), "License", None
            )
            if lic is not None:
                for attr in ("GetLicenseType", "GetLicenseState"):
                    fn = getattr(lic, attr, None)
                    if callable(fn):
                        try:
                            license_info[attr] = str(fn())
                        except Exception as exc:
                            license_info[attr] = "error: %s" % exc
            license_info["available"] = bool(license_info)
        except Exception as exc:
            license_info["available"] = False
            license_info["error"] = str(exc)
        payload["license_probe"] = license_info

        capabilities = {
            "render_document": callable(getattr(c4d.documents, "RenderDocument", None)),
            "load_document": callable(getattr(c4d.documents, "LoadDocument", None)),
            "save_document": callable(getattr(c4d.documents, "SaveDocument", None)),
            "get_active_document": callable(getattr(c4d.documents, "GetActiveDocument", None)),
            "bitmap_save": False,
            "threading": True,
            "video_post": hasattr(c4d, "BaseVideoPost"),
            "bitmap_class": hasattr(c4d, "BaseBitmap"),
            "c4dpy_standalone": True,
        }
        try:
            bmp = c4d.bitmaps.BaseBitmap()
            capabilities["bitmap_save"] = callable(getattr(bmp, "Save", None))
        except Exception as exc:
            capabilities["bitmap_error"] = str(exc)
        payload["capabilities"] = capabilities

        # Count plugin entries without touching any GUI.
        try:
            plugins = c4d.plugins.FilterPluginList(c4d.PLUGINTYPE_ANY, True)
            payload["plugin_count"] = len(plugins)
        except Exception as exc:
            payload["plugin_count_error"] = str(exc)

        # Loaded-user-plugins directory (where a studio may add render plugins).
        try:
            import c4d
            payload["has_redshift"] = any(
                "redshift" in (getattr(p, "GetName", lambda: "")() or "").lower()
                for p in (plugins or [])
            )
        except Exception:
            pass
    except Exception as exc:
        payload["ok"] = False
        payload["error"] = "%s: %s" % (type(exc).__name__, exc)
        try:
            import traceback
            payload["traceback"] = traceback.format_exc()
        except Exception:
            pass
    payload["duration_ms"] = int((time.time() - started) * 1000)
    emit(payload)
    return 0 if payload.get("ok") else 1


if __name__ == "__main__":
    # c4dpy exits by itself once the top-level script returns. The result JSON
    # ("ok") is the source of truth for the PowerShell wrapper, not the exit code.
    main()
    try:
        sys.stdout.flush()
        sys.stderr.flush()
    except Exception:
        pass
