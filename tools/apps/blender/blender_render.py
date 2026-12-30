# -*- coding: utf-8 -*-
"""Render an existing .blend in background mode.

Invoked by blender.ps1:
    blender.exe -b --factory-startup --python-exit-code 1 \
        --python blender_render.py

Arguments arrive as JSON in $DSH_APP_ARGS_JSON (or $DSH_APP_ARGS_FILE).
The .blend on disk is opened read-only and never saved; resolution, fps,
engine, samples and output paths are overridden in memory only.

Modes:
  still      - render one frame to args["still_path"] (PNG/JPEG/BMP/TIFF/EXR)
  frames     - render start_frame..end_frame into args["frames_dir"] as PNG
  animation  - same frame loop as "frames"; blender.ps1 then encodes an mp4

Result: JSON written to $DSH_APP_RESULT_FILE and printed after @@RESULT@@.
"""
import json
import os
import sys
import time
import traceback

import bpy

MARKER = "@@RESULT@@"
STARTED = time.time()
RESULT = {
    "ok": False,
    "app": "blender",
    "mode": None,
    "frames": [],
    "warnings": [],
}


def emit():
    text = json.dumps(RESULT, ensure_ascii=False, sort_keys=True)
    target = os.environ.get("DSH_APP_RESULT_FILE")
    if target:
        try:
            folder = os.path.dirname(target)
            if folder and not os.path.isdir(folder):
                os.makedirs(folder)
            with open(target, "w", encoding="utf-8") as fh:
                fh.write(text)
        except Exception as exc:  # pragma: no cover
            print("render: cannot write result file: %s" % exc)
    print(MARKER + " " + text)
    sys.stdout.flush()
    sys.stderr.flush()


def load_args():
    raw = os.environ.get("DSH_APP_ARGS_JSON")
    if not raw:
        path = os.environ.get("DSH_APP_ARGS_FILE")
        if path and os.path.isfile(path):
            with open(path, "r", encoding="utf-8-sig") as fh:
                raw = fh.read()
    if not raw:
        return {}
    return json.loads(raw)


def engine_candidates(requested):
    """Engine ids are partly dynamic (Cycles registers itself), so the enum
    from RenderSettings.bl_rna is not authoritative. Return candidates in
    preference order and let the caller try to assign them."""
    key = requested.upper()
    aliases = {
        "EEVEE": ["BLENDER_EEVEE", "BLENDER_EEVEE_NEXT"],
        "EEVEE_NEXT": ["BLENDER_EEVEE_NEXT", "BLENDER_EEVEE"],
        "BLENDER_EEVEE": ["BLENDER_EEVEE", "BLENDER_EEVEE_NEXT"],
        "BLENDER_EEVEE_NEXT": ["BLENDER_EEVEE_NEXT", "BLENDER_EEVEE"],
        "WORKBENCH": ["BLENDER_WORKBENCH"],
        "BLENDER_WORKBENCH": ["BLENDER_WORKBENCH"],
        "CYCLES": ["CYCLES"],
    }
    candidates = [requested] + aliases.get(key, [])
    unique = []
    for item in candidates:
        if item and item not in unique:
            unique.append(item)
    return unique


def resolve_engine(scene, render, requested):
    prop = bpy.types.RenderSettings.bl_rna.properties["engine"]
    enum_ids = [item.identifier for item in prop.enum_items]
    last_error = None
    for candidate in engine_candidates(requested):
        if candidate not in enum_ids and candidate != "CYCLES":
            continue
        try:
            render.engine = candidate
            return candidate
        except Exception as exc:  # e.g. Cycles addon disabled
            last_error = exc
    known = ", ".join(enum_ids + ["CYCLES (if the Cycles add-on is enabled)"])
    raise ValueError(
        "unsupported/unavailable engine %r (%s); known engines: %s"
        % (requested, last_error, known)
    )


def image_format_for(path):
    ext = os.path.splitext(path)[1].lower()
    mapping = {
        ".png": "PNG",
        ".jpg": "JPEG",
        ".jpeg": "JPEG",
        ".bmp": "BMP",
        ".tif": "TIFF",
        ".tiff": "TIFF",
        ".exr": "OPEN_EXR",
        ".webp": "WEBP",
    }
    if ext not in mapping:
        raise ValueError(
            "unsupported still image extension %r (use .png/.jpg/.jpeg/.bmp/.tif/.tiff/.exr/.webp)"
            % ext
        )
    return mapping[ext]


def main():
    started = time.time()
    args = load_args()
    RESULT["requested_mode"] = args.get("mode")
    mode = args.get("mode") or "still"
    RESULT["mode"] = mode

    blend = args.get("blend")
    if not blend or not os.path.isfile(blend):
        raise FileNotFoundError("blend file not found: %r" % (blend,))

    RESULT["blend"] = os.path.abspath(blend)
    open_started = time.time()
    try:
        bpy.ops.wm.open_mainfile(filepath=blend, load_ui=False, use_scripts=False)
    except TypeError:
        # Older/newer signatures without use_scripts: fall back to the default.
        bpy.ops.wm.open_mainfile(filepath=blend, load_ui=False)
    RESULT["open_seconds"] = round(time.time() - open_started, 3)

    scene = bpy.context.scene
    if scene is None:
        raise RuntimeError("no active scene after opening blend")
    if scene.camera is None and mode == "still":
        RESULT["warnings"].append("scene has no active camera; render may fail")

    render = scene.render

    # --- overrides (in memory only; the blend is never saved) -----------------
    engine = args.get("engine")
    if engine:
        resolve_engine(scene, render, engine)
    RESULT["engine"] = render.engine

    resolution = args.get("resolution")
    if resolution:
        w, h = int(resolution[0]), int(resolution[1])
        if w <= 0 or h <= 0:
            raise ValueError("resolution must be positive, got %sx%s" % (w, h))
        render.resolution_x = w
        render.resolution_y = h
        render.resolution_percentage = 100
        render.pixel_aspect_x = 1.0
        render.pixel_aspect_y = 1.0
    RESULT["resolution"] = [int(render.resolution_x), int(render.resolution_y)]

    fps = args.get("fps")
    if fps:
        render.fps = int(fps)
        render.fps_base = 1.0
    effective_fps = float(render.fps) / float(render.fps_base or 1.0)
    RESULT["fps"] = round(effective_fps, 3)

    if args.get("film_transparent") is not None:
        render.film_transparent = bool(args["film_transparent"])
        try:
            scene.cycles.film_transparent = bool(args["film_transparent"])
        except Exception:
            pass

    samples = args.get("samples")
    if samples:
        samples = int(samples)
        if render.engine == "CYCLES":
            scene.cycles.samples = samples
            RESULT["samples"] = samples
        elif hasattr(scene, "eevee") and hasattr(scene.eevee, "taa_render_samples"):
            scene.eevee.taa_render_samples = samples
            RESULT["samples"] = samples
        elif render.engine == "BLENDER_WORKBENCH" and hasattr(scene.display, "render_aa"):
            RESULT["warnings"].append(
                "samples override ignored for BLENDER_WORKBENCH (use scene.display.render_aa)"
            )
    if render.engine == "CYCLES":
        RESULT["cycles_device"] = scene.cycles.device
        RESULT["cycles_samples"] = int(scene.cycles.samples)
        RESULT["cycles_denoising"] = bool(scene.cycles.use_denoising)

    # --- output configuration -------------------------------------------------
    render.use_file_extension = False
    render.use_overwrite = True
    img = render.image_settings
    img.color_depth = "8"
    img.compression = 15

    frame_times = []
    render_started = time.time()

    if mode == "still":
        still_path = args.get("still_path")
        if not still_path:
            raise ValueError("mode=still requires still_path")
        still_path = os.path.abspath(still_path)
        folder = os.path.dirname(still_path)
        if folder and not os.path.isdir(folder):
            os.makedirs(folder)
        img.file_format = image_format_for(still_path)
        if img.file_format in ("PNG", "JPEG", "TIFF", "BMP", "WEBP"):
            img.color_mode = "RGBA" if render.film_transparent else "RGB"
        try:
            if img.file_format == "JPEG":
                img.quality = int(args.get("jpeg_quality") or 92)
        except Exception:
            pass
        frame = int(args.get("frame") if args.get("frame") is not None else scene.frame_current)
        if frame < 0:
            raise ValueError("frame must be >= 0, got %s" % frame)
        scene.frame_set(frame)
        render.filepath = still_path
        print("DSH_RENDER mode=still frame=%d path=%s" % (frame, still_path))
        sys.stdout.flush()
        t0 = time.time()
        bpy.ops.render.render(write_still=True)
        dt = time.time() - t0
        if not os.path.isfile(still_path) or os.path.getsize(still_path) <= 0:
            raise RuntimeError("render finished but no output was written: %s" % still_path)
        RESULT["frames"].append(
            {"frame": frame, "path": still_path, "seconds": round(dt, 3), "bytes": os.path.getsize(still_path)}
        )
        RESULT["still_path"] = still_path
    elif mode in ("frames", "animation"):
        frames_dir = args.get("frames_dir")
        if not frames_dir:
            raise ValueError("mode=%s requires frames_dir" % mode)
        frames_dir = os.path.abspath(frames_dir)
        if not os.path.isdir(frames_dir):
            os.makedirs(frames_dir)
        start = args.get("start_frame")
        end = args.get("end_frame")
        if start is None:
            start = scene.frame_start
        if end is None:
            end = scene.frame_end
        RESULT["range_source"] = "scene" if (args.get("start_frame") is None) else "cli"
        start, end = int(start), int(end)
        if start < 0 or end < start:
            raise ValueError("invalid frame range %s..%s" % (start, end))
        img.file_format = "PNG"
        img.color_mode = "RGB"
        img.color_depth = "8"
        img.compression = 15
        total = end - start + 1
        RESULT["start_frame"] = start
        RESULT["end_frame"] = end
        RESULT["frames_dir"] = frames_dir
        for index, frame in enumerate(range(start, end + 1), 1):
            scene.frame_set(frame)
            path = os.path.join(frames_dir, "frame_%04d.png" % frame)
            render.filepath = path
            print("DSH_RENDER mode=%s frame=%d/%d path=%s" % (mode, index, total, path))
            sys.stdout.flush()
            t0 = time.time()
            bpy.ops.render.render(write_still=True)
            dt = time.time() - t0
            if not os.path.isfile(path) or os.path.getsize(path) <= 0:
                raise RuntimeError("render finished but no frame was written: %s" % path)
            frame_times.append(round(dt, 3))
            RESULT["frames"].append(
                {"frame": frame, "path": path, "seconds": round(dt, 3), "bytes": os.path.getsize(path)}
            )
            RESULT["frames_done"] = index
            RESULT["frames_total"] = total
    else:
        raise ValueError("unknown mode %r (expected still|frames|animation)" % mode)

    RESULT["render_seconds"] = round(time.time() - render_started, 3)
    RESULT["frame_seconds"] = frame_times
    RESULT["total_seconds"] = round(time.time() - started, 3)
    RESULT["frame_count"] = len(RESULT["frames"])
    RESULT["camera"] = scene.camera.name if scene.camera else None
    RESULT["scene"] = scene.name
    RESULT["ok"] = True
    RESULT["finished_at"] = time.strftime("%Y-%m-%d %H:%M:%S")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        RESULT["ok"] = False
        RESULT["error"] = "%s: %s" % (type(exc).__name__, exc)
        RESULT["traceback"] = traceback.format_exc()
        RESULT["total_seconds"] = round(time.time() - STARTED, 3)
    emit()
    sys.exit(0 if RESULT.get("ok") else 2)
