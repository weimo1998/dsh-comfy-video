# -*- coding: utf-8 -*-
"""Render an existing .c4d with c4dpy (Cinema 4D 2025 Python).

Invoked by c4d.ps1 render_scene:
    c4dpy.exe [g_disableConsoleOutput=false] c4d_render.py

Arguments (JSON via $DSH_APP_ARGS_JSON / $DSH_APP_ARGS_FILE):
  scene        absolute .c4d path (opened read-only, never saved)
  mode         "still" | "frames" | "animation"
  still_path   output image (mode=still)
  frames_dir   output directory for PNG frames (frames/animation)
  start_frame / end_frame   inclusive frame numbers, null -> document loop range
  frame        still frame (null -> 0)
  fps          optional fps override (else document fps)
  resolution   [w, h] or null (else render settings of the document)
  keep_scene   ignored (documents are never written back)

The document's active render settings (renderer, materials, lights) are used;
only resolution, fps and the frame time are overridden in memory. Renderer
plugins such as Redshift are used as configured by the document.

Result: JSON written to $DSH_APP_RESULT_FILE and printed after @@RESULT@@.
"""
import json
import os
import sys
import time
import traceback

import c4d

MARKER = "@@RESULT@@"
STARTED = time.time()
RESULT = {"ok": False, "app": "c4d", "frames": [], "warnings": []}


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
        except Exception as exc:
            print("render: cannot write result file: %s" % exc)
    print(MARKER + " " + text)
    try:
        sys.stdout.flush()
        sys.stderr.flush()
    except Exception:
        pass


def load_args():
    raw = os.environ.get("DSH_APP_ARGS_JSON")
    if not raw:
        path = os.environ.get("DSH_APP_ARGS_FILE")
        if path and os.path.isfile(path):
            with open(path, "r", encoding="utf-8-sig") as fh:
                raw = fh.read()
    return json.loads(raw) if raw else {}


def make_bitmap(width, height):
    bmp = c4d.bitmaps.BaseBitmap()
    try:
        init_result = bmp.Init(int(width), int(height), 24)
    except TypeError:
        init_result = bmp.Init(int(width), int(height))
    # C4D returns c4d.IMAGERESULT_OK (1 in 2025.3.0, not 0) on success.
    if init_result not in (None, c4d.IMAGERESULT_OK):
        raise RuntimeError("BaseBitmap.Init failed with %r" % (init_result,))
    return bmp


def save_bitmap(bmp, path, fmt):
    folder = os.path.dirname(path)
    if folder and not os.path.isdir(folder):
        os.makedirs(folder)
    try:
        save_result = bmp.Save(path, fmt, c4d.BaseContainer(), c4d.SAVEBIT_0)
    except TypeError:
        save_result = bmp.Save(path, fmt, None, c4d.SAVEBIT_0)
    if save_result != c4d.IMAGERESULT_OK:
        raise RuntimeError("bitmap.Save(%s) failed with %r" % (path, save_result))


def still_format(path):
    ext = os.path.splitext(path)[1].lower()
    mapping = {
        ".png": ("PNG", c4d.FILTER_PNG),
        ".jpg": ("JPEG", c4d.FILTER_JPG),
        ".jpeg": ("JPEG", c4d.FILTER_JPG),
        ".tif": ("TIFF", c4d.FILTER_TIF),
        ".tiff": ("TIFF", c4d.FILTER_TIF),
        ".bmp": ("BMP", c4d.FILTER_BMP),
    }
    if ext not in mapping:
        raise ValueError(
            "unsupported still image extension %r (use .png/.jpg/.jpeg/.tif/.tiff/.bmp)" % ext
        )
    return mapping[ext]


def main():
    args = load_args()
    scene_path = args.get("scene")
    mode = args.get("mode") or "still"
    RESULT["mode"] = mode
    if not scene_path or not os.path.isfile(scene_path):
        raise FileNotFoundError("scene not found: %r" % (scene_path,))
    RESULT["scene"] = os.path.abspath(scene_path)
    RESULT["c4d_version"] = c4d.GetC4DVersion()

    load_started = time.time()
    flags = c4d.SCENEFILTER_OBJECTS | c4d.SCENEFILTER_MATERIALS
    doc = c4d.documents.LoadDocument(scene_path, flags, None)
    if doc is None:
        raise RuntimeError(
            "c4d.documents.LoadDocument returned None (unsupported/corrupt file or missing plugin?)"
        )
    RESULT["load_seconds"] = round(time.time() - load_started, 3)
    c4d.documents.InsertBaseDocument(doc)
    c4d.documents.SetActiveDocument(doc)

    try:
        rd = doc.GetActiveRenderData()
        if rd is None:
            raise RuntimeError("document has no active render data")
        RESULT["renderer"] = "document-default (engine id %s)" % rd[c4d.RDATA_RENDERENGINE]

        doc_fps = doc.GetFps() or 30
        fps = int(args.get("fps") or doc_fps)
        if fps <= 0:
            fps = doc_fps
        doc.SetFps(fps)
        RESULT["fps"] = fps

        width = int(rd[c4d.RDATA_XRES])
        height = int(rd[c4d.RDATA_YRES])
        resolution = args.get("resolution")
        if resolution:
            width, height = int(resolution[0]), int(resolution[1])
            if width <= 0 or height <= 0:
                raise ValueError("resolution must be positive, got %sx%s" % (width, height))
            rd[c4d.RDATA_XRES] = float(width)
            rd[c4d.RDATA_YRES] = float(height)
            try:
                rd[c4d.RDATA_FILMASPECT] = float(width) / float(height)
                rd[c4d.RDATA_PIXELASPECT] = 1.0
            except Exception as exc:
                RESULT["warnings"].append("could not override film/pixel aspect: %s" % exc)
        RESULT["resolution"] = [width, height]

        # Render the current time only; frames are stepped explicitly in Python.
        rdata = rd.GetData()
        try:
            rdata[c4d.RDATA_FRAMESEQUENCE] = c4d.RDATA_FRAMESEQUENCE_CURRENTFRAME
        except Exception as exc:
            RESULT["warnings"].append("could not force current-frame sequence: %s" % exc)
        # SaveDocument/RenderDocument would otherwise also write copies to
        # RDATA_PATH (the scene's configured output path). The adapter saves
        # the bitmap itself, so suppress C4D's implicit image saving.
        try:
            rdata[c4d.RDATA_SAVEIMAGE] = False
        except Exception as exc:
            RESULT["warnings"].append("could not disable RDATA_SAVEIMAGE: %s" % exc)

        def render_frame(frame, path, fmt):
            doc.SetTime(c4d.BaseTime(int(frame), fps))
            try:
                doc.ExecutePasses(None, True, True, True, c4d.BUILDFLAGS_NONE)
            except Exception as exc:
                RESULT["warnings"].append("ExecutePasses: %s" % exc)
            bmp = make_bitmap(width, height)
            t0 = time.time()
            code = c4d.documents.RenderDocument(doc, rdata, bmp, c4d.RENDERFLAGS_EXTERNAL)
            dt = time.time() - t0
            if code != c4d.RENDERRESULT_OK:
                raise RuntimeError("RenderDocument failed for frame %s with code %r" % (frame, code))
            save_bitmap(bmp, path, fmt)
            if not os.path.isfile(path) or os.path.getsize(path) <= 0:
                raise RuntimeError("render finished but output is missing/empty: %s" % path)
            return dt

        if mode == "still":
            still_path = args.get("still_path")
            if not still_path:
                raise ValueError("mode=still requires still_path")
            still_path = os.path.abspath(still_path)
            fmt_name, fmt = still_format(still_path)
            frame = args.get("frame")
            frame = 0 if frame is None else int(frame)
            print("DSH_RENDER mode=still frame=%d path=%s" % (frame, still_path))
            sys.stdout.flush()
            dt = render_frame(frame, still_path, fmt)
            RESULT["frames"].append(
                {"frame": frame, "path": still_path, "seconds": round(dt, 3), "bytes": os.path.getsize(still_path)}
            )
            RESULT["still_path"] = still_path
            RESULT["still_format"] = fmt_name
        elif mode in ("frames", "animation"):
            frames_dir = args.get("frames_dir")
            if not frames_dir:
                raise ValueError("mode=%s requires frames_dir" % mode)
            frames_dir = os.path.abspath(frames_dir)
            if not os.path.isdir(frames_dir):
                os.makedirs(frames_dir)
            start = args.get("start_frame")
            end = args.get("end_frame")
            if start is None or end is None:
                try:
                    loop_min = doc.GetLoopMinTime().GetFrame(doc_fps)
                    loop_max = doc.GetLoopMaxTime().GetFrame(doc_fps)
                    start = loop_min if start is None else start
                    end = loop_max if end is None else end
                    RESULT["range_source"] = "document-loop"
                except Exception as exc:
                    raise ValueError(
                        "start_frame/end_frame not given and document loop range unavailable: %s" % exc
                    )
            start, end = int(start), int(end)
            if start < 0 or end < start:
                raise ValueError("invalid frame range %s..%s" % (start, end))
            total = end - start + 1
            RESULT["start_frame"] = start
            RESULT["end_frame"] = end
            RESULT["frames_dir"] = frames_dir
            for index, frame in enumerate(range(start, end + 1), 1):
                path = os.path.join(frames_dir, "frame_%04d.png" % frame)
                print("DSH_RENDER mode=%s frame=%d/%d path=%s" % (mode, index, total, path))
                sys.stdout.flush()
                dt = render_frame(frame, path, c4d.FILTER_PNG)
                RESULT["frames"].append(
                    {"frame": frame, "path": path, "seconds": round(dt, 3), "bytes": os.path.getsize(path)}
                )
                RESULT["frames_done"] = index
                RESULT["frames_total"] = total
        else:
            raise ValueError("unknown mode %r (expected still|frames|animation)" % mode)

        RESULT["frame_count"] = len(RESULT["frames"])
        RESULT["frame_seconds"] = [f["seconds"] for f in RESULT["frames"]]
        RESULT["total_seconds"] = round(time.time() - STARTED, 3)
        RESULT["ok"] = True
        RESULT["finished_at"] = time.strftime("%Y-%m-%d %H:%M:%S")
    finally:
        try:
            c4d.documents.KillDocument(doc)
        except Exception:
            pass


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        RESULT["ok"] = False
        RESULT["error"] = "%s: %s" % (type(exc).__name__, exc)
        RESULT["traceback"] = traceback.format_exc()
        RESULT["total_seconds"] = round(time.time() - STARTED, 3)
    emit()
