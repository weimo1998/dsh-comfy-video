# -*- coding: utf-8 -*-
"""Probe Blender capabilities from inside Blender (-b --python).

Result is written to $DSH_APP_RESULT_FILE (single JSON object) and also
printed after the @@RESULT@@ marker. Read-only: never touches user files.
"""
import json
import os
import platform
import sys
import time

import bpy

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
        "app": "blender",
        "probe": "blender",
    }
    try:
        payload["blender_version"] = bpy.app.version_string
        payload["blender_version_tuple"] = list(bpy.app.version)
        build_hash = getattr(bpy.app, "build_hash", None)
        if isinstance(build_hash, (bytes, bytearray)):
            build_hash = build_hash.decode("utf-8", "replace")
        payload["blender_build_hash"] = build_hash
        payload["python_version"] = platform.python_version()
        payload["executable"] = bpy.app.binary_path
        payload["background"] = bool(bpy.app.background)

        # Render engines actually registered in this build.
        engines = []
        try:
            prop = bpy.types.RenderSettings.bl_rna.properties["engine"]
            engines = [item.identifier for item in prop.enum_items]
        except Exception as exc:
            payload["engine_enum_error"] = str(exc)
        payload["render_engines"] = engines
        cycles_enabled = "cycles" in set(bpy.context.preferences.addons.keys())
        payload["has_cycles"] = ("CYCLES" in engines) or cycles_enabled
        payload["has_eevee"] = any(e.startswith("BLENDER_EEVEE") for e in engines)
        payload["has_workbench"] = "BLENDER_WORKBENCH" in engines

        # Addons: which render-relevant addons are present / enabled.
        try:
            import addon_utils

            mods = {m.__name__ for m in addon_utils.modules()}
            enabled = set(bpy.context.preferences.addons.keys())
            payload["cycles_addon_present"] = "cycles" in mods
            payload["cycles_addon_enabled"] = "cycles" in enabled
            payload["cycles_addon_default"] = bool(
                addon_utils.check("cycles")[1]
            ) if "cycles" in mods else False
        except Exception as exc:
            payload["addon_probe_error"] = str(exc)

        # Build options relevant to a render pipeline.
        build = {}
        options = getattr(bpy.app, "build_options", None)
        if options is not None:
            for key in (
                "codec_ffmpeg",
                "codec_ogg",
                "codec_opus",
                "codec_vorbis",
                "cycles",
                "openimagedenoise",
                "openvdb",
                "opensubdiv",
                "usd",
                "oidn",
            ):
                if hasattr(options, key):
                    build[key] = bool(getattr(options, key))
        payload["build_options"] = build

        # Quick capability checks used by the render wrapper.
        try:
            scene = bpy.data.scenes[0] if bpy.data.scenes else None
            caps = {
                "open_mainfile": hasattr(bpy.ops.wm, "open_mainfile"),
                "render_op": hasattr(bpy.ops.render, "render"),
                "image_settings": scene is not None and hasattr(scene, "render"),
                "compositor": hasattr(scene, "compositing_node_group") if scene else None,
                "view_settings": scene is not None and hasattr(scene, "view_settings"),
            }
            payload["capabilities"] = caps
        except Exception as exc:
            payload["capabilities_error"] = str(exc)

        payload["ok"] = True
    except Exception as exc:
        payload["ok"] = False
        payload["error"] = "%s: %s" % (type(exc).__name__, exc)
        import traceback

        payload["traceback"] = traceback.format_exc()
    payload["duration_ms"] = int((time.time() - started) * 1000)
    emit(payload)
    return 0 if payload.get("ok") else 1


if __name__ == "__main__":
    main()
