# -*- coding: utf-8 -*-
"""In-editor Unreal probe (runs as `-run=pythonscript -script=ue_probe.py`).

Reports engine version, embedded Python version, project paths and whether
the Python classes exposed by the required plugins are available.
Writes JSON to $DSH_APP_RESULT_FILE and prints it after @@RESULT@@.
"""
import json
import os
import platform
import sys
import time
import traceback

import unreal

MARKER = "@@RESULT@@"
RESULT = {"ok": False, "app": "ue", "mode": "editor_python", "launched": True}

CHECKS = {
    "EditorAssetLibrary": "EditorScriptingUtilities",
    "EditorActorSubsystem": "EditorScriptingUtilities",
    "LevelEditorSubsystem": "EditorScriptingUtilities",
    "LevelSequence": "SequencerScripting",
    "LevelSequenceFactoryNew": "SequencerScripting",
    "MovieSceneSequenceExtensions": "SequencerScripting",
    "MovieSceneCameraCutTrack": "SequencerScripting",
    "MovieScene3DTransformTrack": "SequencerScripting",
    "MoviePipelineQueueSubsystem": "MovieRenderPipeline",
    "MoviePipelineQueue": "MovieRenderPipeline",
    "MoviePipelineExecutorJob": "MovieRenderPipeline",
    "MoviePipelinePIEExecutor": "MovieRenderPipeline",
    "MoviePipelineOutputSetting": "MovieRenderPipeline",
    "MoviePipelineDeferredPassBase": "MovieRenderPipeline",
    "MoviePipelineImageSequenceOutput_PNG": "MovieRenderPipeline",
    "AssetTools": "PythonScriptPlugin",
    "AssetToolsHelpers": "PythonScriptPlugin",
}


def emit():
    text = json.dumps(RESULT, ensure_ascii=False, sort_keys=True, default=str)
    target = os.environ.get("DSH_APP_RESULT_FILE")
    if target:
        try:
            folder = os.path.dirname(target)
            if folder and not os.path.isdir(folder):
                os.makedirs(folder)
            with open(target, "w", encoding="utf-8") as fh:
                fh.write(text)
        except Exception as exc:
            print("probe: cannot write result file: %s" % exc)
    print(MARKER + " " + text)
    try:
        sys.stdout.flush()
    except Exception:
        pass


def main():
    started = time.time()
    try:
        RESULT["engine_version"] = unreal.SystemLibrary.get_engine_version()
        RESULT["python_version"] = platform.python_version()
        RESULT["project_dir"] = unreal.Paths.convert_relative_path_to_full(unreal.Paths.project_dir())
        RESULT["project_content_dir"] = unreal.Paths.convert_relative_path_to_full(unreal.Paths.project_content_dir())
        try:
            RESULT["project_file"] = unreal.Paths.convert_relative_path_to_full(unreal.Paths.get_project_file_path())
        except Exception as exc:
            RESULT["project_file_error"] = str(exc)

        checks = {}
        missing = []
        for name, plugin in CHECKS.items():
            present = hasattr(unreal, name)
            checks[name] = {"present": present, "plugin": plugin}
            if not present:
                missing.append(name)
        RESULT["capabilities"] = checks
        RESULT["missing_capabilities"] = missing
        RESULT["plugins_ready"] = len(missing) == 0

        try:
            project_file = os.path.join(RESULT["project_dir"], os.path.basename(RESULT["project_file"]))
            if os.path.isfile(project_file):
                with open(project_file, "r", encoding="utf-8-sig") as fh:
                    data = json.load(fh)
                RESULT["uproject_plugins"] = [
                    {"name": p.get("Name"), "enabled": bool(p.get("Enabled"))} for p in data.get("Plugins", [])
                ]
        except Exception as exc:
            RESULT["uproject_read_error"] = "%s: %s" % (type(exc).__name__, exc)

        try:
            plugins_obj = getattr(unreal, "Plugins", None)
            RESULT["plugin_manager_api"] = (
                [m for m in dir(plugins_obj) if not m.startswith("_")][:30] if plugins_obj else []
            )
        except Exception as exc:
            RESULT["plugin_manager_error"] = str(exc)

        RESULT["ok"] = True
        RESULT["status"] = "ready" if RESULT["plugins_ready"] else "missing_plugin_classes"
    except Exception as exc:
        RESULT["ok"] = False
        RESULT["error"] = "%s: %s" % (type(exc).__name__, exc)
        RESULT["traceback"] = traceback.format_exc()
    RESULT["duration_ms"] = int((time.time() - started) * 1000)
    emit()


main()
