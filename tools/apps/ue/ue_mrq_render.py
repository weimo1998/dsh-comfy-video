# -*- coding: utf-8 -*-
"""Movie Render Queue renderer executed inside the full Unreal editor.

Launched by ue.ps1 render_mrq:
  UnrealEditor-Cmd.exe <project> -ExecutePythonScript=<this file> -unattended
      -nopause -nosplash -RenderOffscreen -stdout -FullStdOutLogOutput

Flow:
  1. Read JSON args from DSH_APP_ARGS_JSON / DSH_APP_ARGS_FILE.
  2. Load sequence + map assets, compute the inclusive frame range and fps.
  3. Acquire the shared "apps-3d" GPU lock (gpu_lock.py) via subprocess.
  4. Build a MoviePipelineExecutorJob on the MoviePipelineQueueSubsystem
     (Deferred pass + PNG sequence output + output settings), submit it to a
     MoviePipelinePIEExecutor and return control to the editor loop.
  5. Completion/error callbacks write the JSON result, release the GPU lock
     and quit the editor.

The script manages its own lifecycle; it is NOT run through ue_editor_runner.
"""
import glob
import json
import os
import re
import subprocess
import sys
import time
import traceback

import unreal

MARKER = "@@RESULT@@"
RESULT = {
    "ok": False,
    "app": "ue",
    "script": "ue_mrq_render.py",
    "warnings": [],
    "phase": "starting",
}
ARGS = {}
LOCK = {"held": False, "released": False, "acquire": None, "release": None}
STATE = {"finished": False, "submitted": False, "submit_wall": None, "pre_existing": [], "phase_started": time.time()}
KEEPALIVE = []


def load_args():
    raw = os.environ.get("DSH_APP_ARGS_JSON")
    if not raw:
        path = os.environ.get("DSH_APP_ARGS_FILE")
        if path and os.path.isfile(path):
            with open(path, "r", encoding="utf-8-sig") as fh:
                raw = fh.read()
    return json.loads(raw) if raw else {}


def write_result():
    text = json.dumps(RESULT, ensure_ascii=False, sort_keys=True, default=str)
    target = os.environ.get("DSH_APP_RESULT_FILE")
    if target:
        try:
            folder = os.path.dirname(target)
            if folder and not os.path.isdir(folder):
                os.makedirs(folder)
            tmp = target + ".tmp"
            with open(tmp, "w", encoding="utf-8") as fh:
                fh.write(text)
            os.replace(tmp, target)
        except Exception as exc:
            print("mrq: cannot write result file: %s" % exc)
    print(MARKER + " " + text)
    try:
        sys.stdout.flush()
        sys.stderr.flush()
    except Exception:
        pass


def _lock_command(mode):
    cfg = ARGS.get("gpu_lock") or {}
    cmd = [cfg.get("python") or "python", cfg.get("script") or "", mode]
    if mode == "acquire":
        cmd += [cfg.get("label") or "apps-3d", "--wait", str(int(cfg.get("wait") or 3600))]
    return cmd


def call_lock(mode):
    cfg = ARGS.get("gpu_lock") or {}
    if not cfg.get("enabled"):
        return {"ok": True, "skipped": True}
    cmd = _lock_command(mode)
    if mode == "acquire" and (not cmd[1] or not os.path.isfile(cmd[1])):
        return {"ok": False, "error": "gpu_lock.py not found: %r" % (cmd[1],), "command": cmd}
    timeout = 120
    if mode == "acquire":
        timeout = int(cfg.get("wait") or 3600) + 180
    creationflags = 0x08000000 if os.name == "nt" else 0
    try:
        proc = subprocess.run(
            cmd, capture_output=True, text=True, timeout=timeout, creationflags=creationflags
        )
        output = ((proc.stdout or "") + "\n" + (proc.stderr or "")).strip()
        return {"ok": proc.returncode == 0, "exit_code": proc.returncode, "output": output[-800:], "command": cmd}
    except Exception as exc:
        return {"ok": False, "error": "%s: %s" % (type(exc).__name__, exc), "command": cmd}


def acquire_lock():
    result = call_lock("acquire")
    LOCK["acquire"] = result
    RESULT["gpu_lock"] = {"acquire": result, "held": False, "released": False}
    if result.get("ok"):
        LOCK["held"] = True
        RESULT["gpu_lock"]["held"] = True
    return result.get("ok")


def release_lock():
    if not LOCK.get("held") or LOCK.get("released"):
        return
    LOCK["released"] = True
    result = call_lock("release")
    LOCK["release"] = result
    LOCK["held"] = False
    if isinstance(RESULT.get("gpu_lock"), dict):
        RESULT["gpu_lock"]["released"] = bool(result.get("ok"))
        RESULT["gpu_lock"]["release"] = result


def scan_frames(frames_dir):
    """Return PNG files that were produced by this run, sorted by frame number."""
    pre = set(STATE.get("pre_existing") or [])
    files = []
    for path in glob.glob(os.path.join(frames_dir, "*.png")):
        norm = os.path.normcase(os.path.abspath(path))
        if norm in pre:
            continue
        try:
            files.append((os.path.getmtime(path), path))
        except OSError:
            pass
    files.sort(key=lambda item: item[1])
    entries = []
    for _mtime, path in files:
        base = os.path.basename(path)
        m = re.search(r"(\d+)\.png$", base, re.IGNORECASE)
        number = int(m.group(1)) if m else None
        entries.append({"path": path, "file": base, "frame": number, "bytes": os.path.getsize(path)})
    number_values = [e["frame"] for e in entries if e["frame"] is not None]
    if number_values and len(number_values) == len(entries):
        entries.sort(key=lambda e: e["frame"])
        RESULT["start_frame"] = entries[0]["frame"]
        RESULT["end_frame"] = entries[-1]["frame"]
    RESULT["frames"] = entries
    RESULT["frame_files"] = [e["path"] for e in entries]
    RESULT["frame_count"] = len(entries)
    RESULT["actual_frame_numbers"] = number_values
    return entries


def finish():
    if STATE.get("finished"):
        return
    STATE["finished"] = True
    RESULT["seconds"] = round(time.time() - STATE["phase_started"], 3)
    RESULT["finished_at"] = time.strftime("%Y-%m-%d %H:%M:%S")
    try:
        release_lock()
    except Exception as exc:
        RESULT.setdefault("warnings", []).append("lock release: %s" % exc)
    write_result()
    try:
        unreal.SystemLibrary.quit_editor()
    except Exception as exc:
        print("mrq: quit_editor failed: %s" % exc)


def on_executor_finished(*cb_args):
    try:
        RESULT["callback"] = "on_executor_finished"
        RESULT["callback_args"] = [str(a) for a in cb_args]
        flags = [a for a in cb_args if isinstance(a, bool)]
        if flags and not any(flags):
            RESULT["warnings"].append("executor finished callback reported success=False")
        frames_dir = ARGS.get("frames_dir")
        entries = scan_frames(frames_dir) if frames_dir else []
        RESULT["ok"] = len(entries) > 0 and not (flags and not any(flags))
        if not RESULT["ok"] and not RESULT.get("error"):
            RESULT["error"] = "MRQ executor finished but no PNG frames were produced in %s" % frames_dir
        RESULT["phase"] = "finished"
    except Exception as exc:
        RESULT["ok"] = False
        RESULT["error"] = "completion callback failed: %s: %s" % (type(exc).__name__, exc)
        RESULT["traceback"] = traceback.format_exc()
    finally:
        finish()


def on_executor_errored(*cb_args):
    if STATE.get("finished"):
        return
    RESULT["callback"] = "on_executor_errored"
    RESULT["callback_args"] = [str(a) for a in cb_args]
    RESULT["ok"] = False
    RESULT["error"] = "MRQ executor errored: " + " | ".join(str(a) for a in cb_args)[:600]
    RESULT["phase"] = "errored"
    finish()


def add_callable(delegate, fn, name):
    last = None
    for method in ("add_callable_unique", "add_callable", "add"):
        candidate = getattr(delegate, method, None)
        if callable(candidate):
            try:
                candidate(fn)
                RESULT.setdefault("delegate_bindings", {})[name] = method
                return True
            except Exception as exc:
                last = exc
    RESULT.setdefault("warnings", []).append("cannot bind %s: %s" % (name, last))
    return False


def full_object_path(path):
    path = str(path).strip()
    if not path.startswith("/"):
        path = "/" + path
    last = path.rsplit("/", 1)[-1]
    if "." in last:
        return path
    return path + "." + last


def package_path(path):
    return str(path).split(".")[0]


def make_directory_path(path):
    try:
        return unreal.DirectoryPath(path)
    except Exception:
        dp = unreal.DirectoryPath()
        dp.set_editor_property("path", path)
        return dp


def main():
    global ARGS
    ARGS = load_args()
    RESULT["requested"] = {
        "map": ARGS.get("map"),
        "sequence": ARGS.get("sequence"),
        "frames_dir": ARGS.get("frames_dir"),
        "width": ARGS.get("width"),
        "height": ARGS.get("height"),
        "fps": ARGS.get("fps"),
        "start_frame": ARGS.get("start_frame"),
        "end_frame": ARGS.get("end_frame"),
    }
    map_pkg = package_path(ARGS.get("map") or "")
    seq_pkg = package_path(ARGS.get("sequence") or "")
    frames_dir = os.path.abspath(ARGS.get("frames_dir") or "")
    width = int(ARGS.get("width") or 1280)
    height = int(ARGS.get("height") or 720)
    RESULT["frames_dir"] = frames_dir
    RESULT["resolution"] = [width, height]
    if not map_pkg or not seq_pkg or not frames_dir:
        raise ValueError("map, sequence and frames_dir are required")
    if not os.path.isdir(frames_dir):
        os.makedirs(frames_dir)

    # --- asset checks (before taking the GPU lock) -------------------------
    RESULT["phase"] = "loading_assets"
    if not unreal.EditorAssetLibrary.does_asset_exist(map_pkg):
        raise RuntimeError("map asset not found: %s" % map_pkg)
    if not unreal.EditorAssetLibrary.does_asset_exist(seq_pkg):
        raise RuntimeError("sequence asset not found: %s" % seq_pkg)
    sequence = unreal.load_asset(seq_pkg)
    if sequence is None or not isinstance(sequence, unreal.LevelSequence):
        raise RuntimeError("asset is not a LevelSequence: %s" % seq_pkg)
    world = unreal.load_asset(map_pkg)
    if world is None:
        raise RuntimeError("map asset could not be loaded: %s" % map_pkg)

    playback_start = int(sequence.get_playback_start())
    playback_end = int(sequence.get_playback_end())
    display_rate = sequence.get_display_rate()
    seq_fps = 24.0
    try:
        num = float(display_rate.numerator)
        den = float(display_rate.denominator) or 1.0
        if num > 0:
            seq_fps = num / den
    except Exception:
        pass
    RESULT["sequence_playback"] = {"start": playback_start, "end_exclusive": playback_end, "display_fps": seq_fps}
    start = ARGS.get("start_frame")
    end = ARGS.get("end_frame")
    if start is None and end is None:
        start = playback_start
        end = playback_end - 1
    elif start is None or end is None:
        raise ValueError("start_frame and end_frame must be given together (or both omitted)")
    start, end = int(start), int(end)
    fps = float(ARGS.get("fps") or seq_fps or 24.0)
    RESULT["start_frame"] = start
    RESULT["end_frame"] = end
    RESULT["fps"] = fps
    RESULT["requested_frame_count"] = end - start + 1

    # --- GPU lock, only around the actual render submission ---------------
    RESULT["phase"] = "acquiring_gpu_lock"
    if not acquire_lock():
        raise RuntimeError("could not acquire apps-3d GPU lock: %s" % json.dumps(LOCK.get("acquire"), ensure_ascii=False))

    RESULT["phase"] = "building_queue"
    subsystem = unreal.get_editor_subsystem(unreal.MoviePipelineQueueSubsystem)
    if subsystem is None:
        raise RuntimeError("MoviePipelineQueueSubsystem is unavailable (is MovieRenderPipeline enabled?)")
    queue = subsystem.get_queue()
    try:
        queue.delete_all_jobs()
    except Exception as exc:
        RESULT["warnings"].append("delete_all_jobs: %s" % exc)

    job = queue.allocate_new_job(unreal.MoviePipelineExecutorJob)
    try:
        job.set_editor_property("job_name", "DSH_MRQ_%s" % time.strftime("%H%M%S"))
        job.set_editor_property("author", "DSH video-production adapter")
    except Exception as exc:
        RESULT["warnings"].append("job metadata: %s" % exc)
    try:
        job.set_editor_property("sequence", unreal.SoftObjectPath(full_object_path(seq_pkg)))
        job.set_editor_property("map", unreal.SoftObjectPath(full_object_path(map_pkg)))
    except Exception as exc:
        RESULT["warnings"].append("SoftObjectPath setter fallback: %s" % exc)
        job.sequence = unreal.SoftObjectPath(full_object_path(seq_pkg))
        job.map = unreal.SoftObjectPath(full_object_path(map_pkg))

    config = job.get_configuration()
    if config is None:
        raise RuntimeError("job.get_configuration() returned None")
    output = config.find_or_add_setting_by_class(unreal.MoviePipelineOutputSetting)
    if output is None:
        raise RuntimeError("could not add MoviePipelineOutputSetting")
    output.set_editor_property("output_directory", make_directory_path(frames_dir))
    output.set_editor_property("file_name_format", "frame_{frame_number}")
    output.set_editor_property("zero_pad_frame_numbers", 4)
    output.set_editor_property("output_resolution", unreal.IntPoint(x=width, y=height))
    output.set_editor_property("override_existing_output", True)
    try:
        output.set_editor_property("flush_disk_writes_per_shot", True)
    except Exception as exc:
        RESULT["warnings"].append("flush_disk_writes_per_shot: %s" % exc)
    output.set_editor_property("use_custom_frame_rate", True)
    output.set_editor_property("output_frame_rate", unreal.FrameRate(numerator=int(round(fps)), denominator=1))
    output.set_editor_property("use_custom_playback_range", True)
    output.set_editor_property("custom_start_frame", start)
    output.set_editor_property("custom_end_frame", end)

    deferred = config.find_or_add_setting_by_class(unreal.MoviePipelineDeferredPassBase)
    png = config.find_or_add_setting_by_class(unreal.MoviePipelineImageSequenceOutput_PNG)
    if deferred is None or png is None:
        raise RuntimeError("could not add DeferredPass / PNG output settings")
    try:
        png.set_editor_property("write_alpha", False)
    except Exception as exc:
        RESULT["warnings"].append("write_alpha: %s" % exc)
    try:
        aa = config.find_or_add_setting_by_class(unreal.MoviePipelineAntiAliasingSetting)
        if aa is not None:
            aa.set_editor_property("spatial_sample_count", 1)
            aa.set_editor_property("temporal_sample_count", 1)
            aa.set_editor_property("override_anti_aliasing", True)
    except Exception as exc:
        RESULT["warnings"].append("anti-aliasing setting: %s" % exc)
    try:
        RESULT["settings"] = sorted(
            [str(s.get_class().get_name()) for s in config.get_all_settings()]
        )
    except Exception as exc:
        RESULT["warnings"].append("listing settings: %s" % exc)

    # Remember files that existed before submitting so a reused frame folder
    # does not contribute stale frames to the result.
    STATE["pre_existing"] = [os.path.normcase(os.path.abspath(p)) for p in glob.glob(os.path.join(frames_dir, "*.png"))]
    RESULT["pre_existing_png_count"] = len(STATE["pre_existing"])

    executor = unreal.MoviePipelinePIEExecutor()
    try:
        if hasattr(executor, "set_is_rendering_offscreen"):
            executor.set_is_rendering_offscreen(True)
    except Exception as exc:
        RESULT["warnings"].append("offscreen setting: %s" % exc)
    delegate = executor.on_executor_finished_delegate
    bound_finished = add_callable(delegate, on_executor_finished, "on_executor_finished_delegate")
    try:
        add_callable(executor.on_executor_errored_delegate, on_executor_errored, "on_executor_errored_delegate")
    except Exception as exc:
        RESULT["warnings"].append("error delegate: %s" % exc)
    if not bound_finished:
        raise RuntimeError("could not bind on_executor_finished_delegate")
    KEEPALIVE.extend([on_executor_finished, on_executor_errored, executor])

    STATE["submit_wall"] = time.time()
    RESULT["phase"] = "submitting"
    print("DSH_MRQ submitting map=%s sequence=%s frames=%s..%s fps=%s -> %s" % (map_pkg, seq_pkg, start, end, fps, frames_dir))
    sys.stdout.flush()
    submitted = False
    last_error = None
    for method in ("render_queue_with_executor", "render_queue_with_executor_instance"):
        candidate = getattr(subsystem, method, None)
        if not callable(candidate):
            continue
        try:
            candidate(executor)
            submitted = True
            RESULT["submit_method"] = method
            break
        except Exception as exc:
            last_error = exc
    if not submitted:
        raise RuntimeError("could not submit MRQ queue: %s" % last_error)
    STATE["submitted"] = True
    RESULT["phase"] = "rendering"
    RESULT["submitted_at"] = time.strftime("%Y-%m-%d %H:%M:%S")
    print("DSH_MRQ submitted; waiting for executor callback")
    sys.stdout.flush()


try:
    main()
except BaseException as exc:
    RESULT["ok"] = False
    RESULT["error"] = "%s: %s" % (type(exc).__name__, exc)
    RESULT["traceback"] = traceback.format_exc()
    RESULT["phase"] = "failed"
    finish()
