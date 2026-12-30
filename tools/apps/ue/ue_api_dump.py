# -*- coding: utf-8 -*-
"""Read-only Unreal Python API dump used while developing the UE adapter.

Run as a commandlet:
  UnrealEditor-Cmd.exe <project> -run=pythonscript -script=ue_api_dump.py
Writes the names of relevant classes/methods to $DSH_APP_RESULT_FILE.
"""
import json
import os
import sys
import traceback

import unreal

MARKER = "@@RESULT@@"
RESULT = {"ok": False, "app": "ue", "script": "ue_api_dump.py"}


def names(obj, limit=400):
    try:
        items = [n for n in dir(obj) if not n.startswith("_")]
        return items[:limit]
    except Exception as exc:
        return ["<error: %s>" % exc]


def cdo_props(cls, limit=200):
    out = {"class": getattr(cls, "__name__", str(cls))}
    for getter in (
        lambda: unreal.get_default_object(cls),
        lambda: cls.get_default_object(),
    ):
        try:
            cdo = getter()
            out["dir"] = names(cdo, limit)
            return out
        except Exception as exc:
            out["error"] = "%s: %s" % (type(exc).__name__, exc)
    return out


def try_help(obj):
    try:
        return str(getattr(obj, "__doc__", "") or "")[:4000]
    except Exception as exc:
        return "error: %s" % exc


def main():
    classes = [
        "MovieSceneSequenceExtensions",
        "LevelSequence",
        "MovieSceneBindingProxy",
        "MovieSceneTrack",
        "MovieSceneCameraCutTrack",
        "MovieSceneCameraCutSection",
        "MovieScene3DTransformTrack",
        "MovieScene3DTransformSection",
        "MovieSceneScriptingDoubleChannel",
        "MovieSceneScriptingFloatChannel",
        "MoviePipelineQueueSubsystem",
        "MoviePipelineQueue",
        "MoviePipelineExecutorJob",
        "MoviePipelinePIEExecutor",
        "MoviePipelineOutputSetting",
        "MoviePipelineDeferredPassBase",
        "MoviePipelineImageSequenceOutput_PNG",
        "MoviePipelineAntiAliasingSetting",
        "MoviePipelineCameraSetting",
        "MoviePipelineConsoleVariableSetting",
        "LevelEditorSubsystem",
        "EditorActorSubsystem",
        "EditorAssetLibrary",
        "AssetTools",
        "AssetToolsHelpers",
        "LevelSequenceFactoryNew",
        "CineCameraActor",
        "MovieSceneCameraCutParams",
        "MoviePipelineExecutorFinishedDelegate",
        "MoviePipelineMP4EncoderOutput",
    ]
    for name in classes:
        cls = getattr(unreal, name, None)
        if cls is None:
            RESULT[name] = {"present": False}
            continue
        RESULT[name] = {"present": True, "dir": names(cls, 450)}

    RESULT["docs"] = {}
    for name in (
        "MovieSceneSequenceExtensions",
        "MovieSceneCameraCutSection",
        "MovieSceneBindingProxy",
        "MoviePipelinePIEExecutor",
        "MoviePipelineQueueSubsystem",
        "LevelEditorSubsystem",
        "EditorActorSubsystem",
    ):
        cls = getattr(unreal, name, None)
        if cls is not None:
            RESULT["docs"][name] = try_help(cls)

    # Key default-object property listings.
    RESULT["cdos"] = {}
    for name in (
        "MoviePipelineOutputSetting",
        "MoviePipelineAntiAliasingSetting",
        "MoviePipelineDeferredPassBase",
        "MoviePipelineImageSequenceOutput_PNG",
        "MoviePipelineExecutorJob",
        "MoviePipelineCameraSetting",
        "MovieSceneCameraCutSection",
        "MovieScene3DTransformSection",
    ):
        cls = getattr(unreal, name, None)
        if cls is not None:
            RESULT["cdos"][name] = cdo_props(cls)

    RESULT["ok"] = True


try:
    main()
except Exception as exc:
    RESULT["ok"] = False
    RESULT["error"] = "%s: %s" % (type(exc).__name__, exc)
    RESULT["traceback"] = traceback.format_exc()

text = json.dumps(RESULT, ensure_ascii=False, sort_keys=True)
target = os.environ.get("DSH_APP_RESULT_FILE")
if target:
    try:
        with open(target, "w", encoding="utf-8") as fh:
            fh.write(text)
    except Exception as exc:
        print("cannot write result file: %s" % exc)
print(MARKER + " " + text)
try:
    sys.stdout.flush()
except Exception:
    pass
