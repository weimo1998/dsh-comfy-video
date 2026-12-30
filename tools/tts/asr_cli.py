#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""DSH 视频生产线 · 语音识别 / 字幕生成 CLI。

使用已安装 ASR 依赖的 Python 环境运行（建议单独的虚拟环境）：
    python asr_cli.py transcribe ...
    python asr_cli.py subtitles ...

模型：
    Qwen3-ASR-1.7B            （语音识别，自动分块）
    Qwen3-ForcedAligner-0.6B  （词/字级时间戳 + 给定文稿强制对齐）

子命令：
    transcribe --input <audio/video> --out <json> [--language Chinese]
    subtitles  --input <audio/video> --out <srt>  [--script <txt>] [--language Chinese]

    * subtitles 带 --script 时：只加载 ForcedAligner，对给定文稿做对齐，不重新识别；
      音频需 <= 约 175 秒（ForcedAligner 单次约 5 分钟以内，留安全余量）。
    * subtitles 不带 --script 时：Qwen3-ASR 识别 + ForcedAligner 时间戳，自动分段成 SRT。
    * --input 可以是音频或视频（内部用 imageio-ffmpeg 解码为 16k 单声道，支持中文路径）。

约定：
    * 标准输出最后一行永远是单行 JSON（ok=true/false）。
    * 中文错误信息写到 stderr；失败退出码非 0。
    * 不依赖当前工作目录；支持中文路径。
    * 本 CLI 不负责 GPU 互斥锁；GPU 推理前请由调用方执行
      gpu_lock.py acquire <label> --wait N，结束后 release。

环境变量覆盖：
    DSH_ASR_MODEL_ROOT          模型根目录（默认 ~/Videos/DSH-Video-Studio/models/tts）
    DSH_ASR_MODEL               ASR 模型目录（默认 <root>\\Qwen3-ASR-1.7B）
    DSH_ASR_ALIGNER_MODEL       ForcedAligner 目录（默认 <root>\\Qwen3-ForcedAligner-0.6B）
    DSH_ASR_DEVICE              设备（默认 cuda:0，若无 GPU 则为 cpu）
    DSH_ASR_DEBUG=1             出错时在 stderr 打印完整堆栈
"""
from __future__ import annotations

import argparse
import gc
import importlib.metadata as importlib_metadata
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
import wave
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable

_OUTPUT_ROOT = Path(os.environ.get("DSH_VIDEO_OUTPUT_DIR") or (Path.home() / "Videos" / "DSH-Video-Studio"))
DEFAULT_MODEL_ROOT = _OUTPUT_ROOT / "models" / "tts"
DEFAULT_ASR_NAME = "Qwen3-ASR-1.7B"
DEFAULT_ALIGNER_NAME = "Qwen3-ForcedAligner-0.6B"
MAX_FORCE_ALIGN_SECONDS = 175.0  # ForcedAligner 单次约 5 分钟；留出安全余量

ALIGNER_LANGUAGES = {
    "Chinese", "English", "Cantonese", "French", "German", "Italian",
    "Japanese", "Korean", "Portuguese", "Russian", "Spanish",
}
CJK_LANGUAGES = {"Chinese", "Cantonese", "Japanese", "Korean"}

_LANGUAGE_ALIASES = {
    "zh": "Chinese", "chinese": "Chinese", "中文": "Chinese", "普通话": "Chinese",
    "mandarin": "Chinese",
    "en": "English", "english": "English", "英文": "English", "英语": "English",
    "yue": "Cantonese", "cantonese": "Cantonese", "粤语": "Cantonese",
    "广东话": "Cantonese",
    "ja": "Japanese", "japanese": "Japanese", "日语": "Japanese", "日本語": "Japanese",
    "ko": "Korean", "korean": "Korean", "韩语": "Korean",
    "fr": "French", "french": "French", "法语": "French",
    "de": "German", "german": "German", "德语": "German",
    "it": "Italian", "italian": "Italian", "意大利语": "Italian",
    "pt": "Portuguese", "portuguese": "Portuguese", "葡萄牙语": "Portuguese",
    "ru": "Russian", "russian": "Russian", "俄语": "Russian",
    "es": "Spanish", "spanish": "Spanish", "西班牙语": "Spanish",
}
_AUTO_VALUES = {"", "auto", "none", "auto-detect", "auto_detect", "自动"}

_SENTENCE_END = set("。！？!?；;…")
_SECONDARY = set("，,、：:")
_CLOSERS = set("”’」』）)]】》\"'")


class CliError(Exception):
    """面向用户的、带中文说明的错误。"""

    def __init__(self, message: str, hint: str | None = None):
        super().__init__(message)
        self.message = message
        self.hint = hint


# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------

def _reconfigure_stdio() -> None:
    for name in ("stdout", "stderr"):
        stream = getattr(sys, name)
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


def _now_iso() -> str:
    return datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds")


def _emit(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def _version(pkg: str) -> str | None:
    try:
        return importlib_metadata.version(pkg)
    except Exception:
        return None


def _model_root() -> Path:
    return Path(os.environ.get("DSH_ASR_MODEL_ROOT", str(DEFAULT_MODEL_ROOT)))


def _asr_model_dir(args) -> Path:
    if getattr(args, "model", None):
        return Path(args.model).expanduser().resolve()
    env = os.environ.get("DSH_ASR_MODEL")
    if env:
        return Path(env).expanduser()
    return _model_root() / DEFAULT_ASR_NAME


def _aligner_model_dir(args) -> Path:
    if getattr(args, "aligner_model", None):
        return Path(args.aligner_model).expanduser().resolve()
    env = os.environ.get("DSH_ASR_ALIGNER_MODEL")
    if env:
        return Path(env).expanduser()
    return _model_root() / DEFAULT_ALIGNER_NAME


def _require_model_dir(model_dir: Path, label: str) -> None:
    if not model_dir.is_dir():
        raise CliError(
            f"{label} 模型目录不存在：{model_dir}",
            hint="请确认模型已下载到该目录，或用环境变量 / --model 覆盖模型路径（见 README）。",
        )
    weights = []
    for pattern in ("*.safetensors", "*.pth", "*.pt", "*.bin", "*.ckpt"):
        weights.extend(model_dir.glob(pattern))
    if not (model_dir / "config.json").is_file() or not weights:
        raise CliError(
            f"{label} 模型目录不完整（缺少 config.json 或权重文件）：{model_dir}",
            hint="请重新用 modelscope download 下载模型，确认 snapshot 完整。",
        )


def _normalize_language(value: Any, *, for_aligner: bool) -> str | None:
    if value is None:
        return None
    s = str(value).strip()
    if s.lower() in _AUTO_VALUES:
        return None
    mapped = _LANGUAGE_ALIASES.get(s.lower(), s)
    for known in list(ALIGNER_LANGUAGES) + ["Arabic", "Thai", "Vietnamese", "Indonesian",
                                            "Malay", "Dutch", "Swedish", "Danish",
                                            "Finnish", "Polish", "Czech", "Filipino",
                                            "Persian", "Greek", "Hungarian",
                                            "Macedonian", "Romanian", "Turkish", "Hindi"]:
        if mapped.lower() == known.lower():
            mapped = known
            break
    if for_aligner and mapped not in ALIGNER_LANGUAGES:
        raise CliError(
            f"ForcedAligner 不支持语言：{value}",
            hint="支持：" + " / ".join(sorted(ALIGNER_LANGUAGES)),
        )
    return mapped


def _auto_max_chars(language: str | None, explicit: int | None) -> int:
    if explicit and int(explicit) > 0:
        return int(explicit)
    return 22 if (language or "") in CJK_LANGUAGES else 42


def _is_cjk_text(text: str) -> bool:
    letters = [ch for ch in text if ch.isalpha()]
    if not letters:
        return True
    cjk = sum(1 for ch in letters if "\u3400" <= ch <= "\u9fff" or "\uf900" <= ch <= "\ufaff")
    return cjk / len(letters) >= 0.2


# ---------------------------------------------------------------------------
# FFmpeg 解码（imageio-ffmpeg 自带二进制，不依赖 PATH）
# ---------------------------------------------------------------------------

def _ffmpeg_exe() -> str:
    try:
        import imageio_ffmpeg

        exe = imageio_ffmpeg.get_ffmpeg_exe()
        if exe and Path(exe).is_file():
            return exe
    except Exception:
        pass
    exe = shutil.which("ffmpeg")
    if exe:
        return exe
    raise CliError(
        "未找到 FFmpeg，无法解码音视频。",
        hint="在 venv-asr 中安装：pip install imageio-ffmpeg",
    )


def _decode_media(input_path: Path, dst_wav: Path) -> Path:
    """把任意音频 / 视频解码为 16kHz 单声道 PCM WAV。"""
    dst_wav.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        _ffmpeg_exe(),
        "-nostdin",
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-i",
        str(input_path),
        "-vn",
        "-ac",
        "1",
        "-ar",
        "16000",
        "-c:a",
        "pcm_s16le",
        str(dst_wav),
    ]
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=7200,
    )
    if proc.returncode != 0 or not dst_wav.is_file() or dst_wav.stat().st_size <= 44:
        tail = (proc.stderr or "").strip()[-600:]
        raise CliError(
            f"无法解码输入音视频：{input_path.name}（{tail or '未知 FFmpeg 错误'}）",
            hint="请确认文件存在且包含有效音轨；支持 FFmpeg 可解码的 wav/mp3/flac/m4a/mp4/mov/mkv/webm 等格式。",
        )
    return dst_wav


def _wav_duration(path: Path) -> float:
    try:
        with wave.open(str(path), "rb") as wf:
            rate = wf.getframerate()
            frames = wf.getnframes()
            if rate <= 0:
                raise ValueError("invalid sample rate")
            return frames / float(rate)
    except Exception as exc:
        raise CliError(f"无法读取解码后的 WAV 时长：{exc}")


# ---------------------------------------------------------------------------
# 文本 → 字幕分段
# ---------------------------------------------------------------------------

def _split_sentences(text: str) -> list[str]:
    text = re.sub(r"\s+", " ", text).strip()
    if not text:
        return []
    out: list[str] = []
    buf: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        buf.append(ch)
        boundary = ch in _SENTENCE_END
        if ch == ".":
            boundary = (i + 1 >= n) or text[i + 1].isspace()
        if boundary:
            j = i + 1
            while j < n and text[j] in _SENTENCE_END:
                buf.append(text[j])
                j += 1
            while j < n and text[j] in _CLOSERS:
                buf.append(text[j])
                j += 1
            piece = "".join(buf).strip()
            if piece:
                out.append(piece)
            buf = []
            i = j
            continue
        i += 1
    if buf:
        piece = "".join(buf).strip()
        if piece:
            out.append(piece)
    return out


def _hard_wrap(text: str, max_chars: int) -> list[str]:
    return [text[i:i + max_chars] for i in range(0, len(text), max_chars) if text[i:i + max_chars]]


def _wrap_words(text: str, max_chars: int) -> list[str]:
    words = text.split()
    lines: list[str] = []
    cur = ""
    for word in words:
        if len(word) > max_chars:
            if cur:
                lines.append(cur)
                cur = ""
            lines.extend(_hard_wrap(word, max_chars))
            continue
        cand = word if not cur else cur + " " + word
        if len(cand) <= max_chars:
            cur = cand
        else:
            if cur:
                lines.append(cur)
            cur = word
    if cur:
        lines.append(cur)
    return lines or [text]


def _split_long_piece(piece: str, max_chars: int, cjk: bool) -> list[str]:
    piece = piece.strip()
    if not piece:
        return []
    if len(piece) <= max_chars:
        return [piece]
    if not cjk:
        return _wrap_words(piece, max_chars)
    # 先按次级标点（逗号、顿号、冒号）切，再贪心合并到 <= max_chars
    fragments: list[str] = []
    buf: list[str] = []
    for ch in piece:
        buf.append(ch)
        if ch in _SECONDARY:
            fragments.append("".join(buf).strip())
            buf = []
    if "".join(buf).strip():
        fragments.append("".join(buf).strip())
    cues: list[str] = []
    cur = ""
    for frag in fragments:
        if not frag:
            continue
        if len(frag) > max_chars:
            if cur:
                cues.append(cur)
                cur = ""
            if cjk:
                cues.extend(_hard_wrap(frag, max_chars))
            else:
                cues.extend(_wrap_words(frag, max_chars))
        elif len(cur) + len(frag) <= max_chars:
            cur += frag
        else:
            if cur:
                cues.append(cur)
            cur = frag
    if cur:
        cues.append(cur)
    return cues


def split_text_to_cues(text: str, max_chars: int, language: str | None) -> list[str]:
    cjk = _is_cjk_text(text)
    cues: list[str] = []
    for sentence in _split_sentences(text):
        cues.extend(_split_long_piece(sentence, max_chars, cjk))
    return cues


def build_script_cues(script_text: str, max_chars: int, language: str | None) -> list[str]:
    """有文稿时：用户显式换行优先视为字幕行；过长行再按句子 / 长度细分。"""
    text = script_text.replace("\r\n", "\n").replace("\r", "\n")
    cues: list[str] = []
    for raw_line in text.split("\n"):
        line = raw_line.strip()
        if not line:
            continue
        if len(line) <= max_chars:
            cues.append(line)
        else:
            cues.extend(split_text_to_cues(line, max_chars, language))
    return cues


def _read_script(path: Path) -> tuple[str, str]:
    data = path.read_bytes()
    for enc in ("utf-8-sig", "utf-8", "gb18030"):
        try:
            return data.decode(enc), enc
        except UnicodeDecodeError:
            continue
    raise CliError(
        f"无法解码文稿文件（已尝试 UTF-8 / GB18030）：{path}",
        hint="请把 --script 另存为 UTF-8 文本。",
    )


# ---------------------------------------------------------------------------
# 时间戳 → 字幕条
# ---------------------------------------------------------------------------

def _extract_items(align_result: Any) -> list[dict[str, Any]]:
    if align_result is None:
        return []
    items = getattr(align_result, "items", align_result)
    out: list[dict[str, Any]] = []
    try:
        iterator = list(items)
    except TypeError:
        return []
    for it in iterator:
        if isinstance(it, dict):
            text = it.get("text", "")
            start = it.get("start_time", it.get("start", 0.0))
            end = it.get("end_time", it.get("end", 0.0))
        else:
            text = getattr(it, "text", "")
            start = getattr(it, "start_time", getattr(it, "start", 0.0))
            end = getattr(it, "end_time", getattr(it, "end", 0.0))
        out.append({"text": str(text), "start": float(start), "end": float(end)})
    return out


def _content(text: str) -> str:
    return "".join(ch.casefold() for ch in str(text) if ch.isalnum())


def _map_cues_to_items(
    cues: list[str], items: list[dict[str, Any]]
) -> tuple[list[tuple[int, int] | None], str, list[str]]:
    """把每条字幕文本映射到 aligner 的 token 区间。

    返回 (spans, mode, warnings)。mode: "exact" 或 "proportional"。
    """
    warnings: list[str] = []
    n = len(items)
    if n == 0:
        raise CliError("对齐 / 识别未返回任何时间戳 token，无法生成字幕。")

    stream_parts: list[str] = []
    owner: list[int] = []
    for idx, item in enumerate(items):
        content = _content(item.get("text", ""))
        stream_parts.append(content)
        owner.extend([idx] * len(content))
    stream = "".join(stream_parts)

    spans: list[tuple[int, int] | None] = []
    pos = 0
    exact_ok = bool(stream)
    if exact_ok:
        for cue in cues:
            content = _content(cue)
            if not content:
                spans.append(None)
                continue
            k = stream.find(content, pos)
            if k < 0:
                exact_ok = False
                break
            spans.append((owner[k], owner[k + len(content) - 1]))
            pos = k + len(content)

    if exact_ok and any(span is not None for span in spans):
        return spans, "exact", warnings

    # 回退：按内容字符数比例把 cues 分配到 items（对齐文本被规范化导致精确匹配失败时）
    warnings.append(
        "字幕文本与对齐 token 未能逐字精确匹配，已按字符数比例分配时间段（时间可能略有偏差）。"
    )
    weights = [max(1, len(_content(cue))) for cue in cues]
    total = float(sum(weights))
    spans = []
    cursor = 0
    cumulative = 0.0
    for weight in weights:
        cumulative += weight
        end_exclusive = int(round(cumulative / total * n))
        end_exclusive = max(cursor + 1, min(n, end_exclusive))
        if cursor >= n:
            spans.append((n - 1, n - 1))
        else:
            spans.append((cursor, end_exclusive - 1))
            cursor = end_exclusive
    return spans, "proportional", warnings


def _build_timed_cues(
    cues: list[str],
    items: list[dict[str, Any]],
    duration: float,
) -> tuple[list[dict[str, Any]], str, list[str]]:
    spans, mode, warnings = _map_cues_to_items(cues, items)
    timed: list[dict[str, Any]] = []
    for cue, span in zip(cues, spans):
        if span is None:
            continue
        first, last = span
        first = max(0, min(first, len(items) - 1))
        last = max(first, min(last, len(items) - 1))
        start = float(items[first]["start"])
        end = float(items[last]["end"])
        if end <= start:
            end = start + 0.05
        start = max(0.0, min(start, duration if duration > 0 else start))
        end = max(0.0, min(end, duration if duration > 0 else end))
        if end <= start:
            end = min(duration if duration > 0 else start + 0.05, start + 0.05)
        if end <= start:
            continue
        timed.append({"text": cue.strip(), "start": start, "end": end})

    timed.sort(key=lambda c: (c["start"], c["end"]))
    # 去重叠 + 保证最短时长
    for i in range(len(timed)):
        nxt = timed[i + 1]["start"] if i + 1 < len(timed) else (duration if duration > 0 else timed[i]["end"])
        if timed[i]["end"] > nxt:
            timed[i]["end"] = max(timed[i]["start"], nxt)
        if timed[i]["end"] - timed[i]["start"] < 0.02:
            target = min(duration if duration > 0 else timed[i]["start"] + 0.05,
                         timed[i]["start"] + 0.05)
            if i + 1 < len(timed) and target > timed[i + 1]["start"]:
                target = timed[i + 1]["start"]
            timed[i]["end"] = target
        if timed[i]["end"] <= timed[i]["start"]:
            timed[i]["end"] = timed[i]["start"] + 0.02
    for i, cue in enumerate(timed, start=1):
        cue["index"] = i
        cue["start"] = round(cue["start"], 3)
        cue["end"] = round(cue["end"], 3)
    return timed, mode, warnings


def _format_srt_time(seconds: float) -> str:
    ms = max(0, int(round(float(seconds) * 1000)))
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


def _wrap_cue_lines(text: str, max_chars: int) -> list[str]:
    text = re.sub(r"\s+", " ", text).strip()
    if not text:
        return []
    if len(text) <= max_chars:
        return [text]
    if _is_cjk_text(text):
        return _hard_wrap(text, max_chars)
    return _wrap_words(text, max_chars)


def _build_srt(cues: list[dict[str, Any]], max_chars: int) -> str:
    blocks: list[str] = []
    for i, cue in enumerate(cues, start=1):
        lines = _wrap_cue_lines(cue["text"], max_chars) or [cue["text"]]
        blocks.append(
            f"{i}\n{_format_srt_time(cue['start'])} --> {_format_srt_time(cue['end'])}\n"
            + "\n".join(lines)
        )
    return "\n\n".join(blocks) + "\n"


# ---------------------------------------------------------------------------
# 模型加载 / 推理
# ---------------------------------------------------------------------------

def _import_torch():
    try:
        import torch
    except Exception as exc:  # pragma: no cover
        raise CliError(
            f"无法导入 torch：{type(exc).__name__}: {exc}",
            hint="请确认使用 venv-asr 的 Python 运行本脚本（不要用系统 Python 或 ComfyUI 的 venv）。",
        )
    return torch


def _resolve_device(torch, requested: str | None) -> str:
    device = requested or os.environ.get("DSH_ASR_DEVICE")
    if device:
        return str(device)
    return "cuda:0" if torch.cuda.is_available() else "cpu"


def _reset_peak(torch) -> None:
    try:
        if torch.cuda.is_available():
            torch.cuda.reset_peak_memory_stats()
    except Exception:
        pass


def _fill_vram(payload: dict[str, Any], torch) -> None:
    try:
        if torch.cuda.is_available():
            payload["device_name"] = torch.cuda.get_device_name(0)
            payload["peak_vram_gb"] = round(torch.cuda.max_memory_allocated() / 1024**3, 3)
            payload["peak_vram_reserved_gb"] = round(torch.cuda.max_memory_reserved() / 1024**3, 3)
    except Exception:
        pass


def _load_asr_bundle(asr_dir: Path, aligner_dir: Path, device: str, max_new_tokens: int):
    torch = _import_torch()
    try:
        from qwen_asr import Qwen3ASRModel
    except Exception as exc:
        raise CliError(
            f"无法导入 qwen_asr：{type(exc).__name__}: {exc}",
            hint="请确认使用 venv-asr 的 Python 运行，并已安装 qwen-asr。",
        )
    dtype = torch.bfloat16 if str(device).startswith("cuda") else torch.float32
    model = Qwen3ASRModel.from_pretrained(
        str(asr_dir),
        dtype=dtype,
        device_map=device,
        forced_aligner=str(aligner_dir),
        forced_aligner_kwargs=dict(dtype=dtype, device_map=device),
        max_inference_batch_size=8,
        max_new_tokens=int(max_new_tokens),
    )
    return torch, model


def _load_aligner_only(aligner_dir: Path, device: str):
    torch = _import_torch()
    try:
        from qwen_asr import Qwen3ForcedAligner
    except Exception as exc:
        raise CliError(
            f"无法导入 qwen_asr：{type(exc).__name__}: {exc}",
            hint="请确认使用 venv-asr 的 Python 运行，并已安装 qwen-asr。",
        )
    dtype = torch.bfloat16 if str(device).startswith("cuda") else torch.float32
    aligner = Qwen3ForcedAligner.from_pretrained(
        str(aligner_dir),
        dtype=dtype,
        device_map=device,
    )
    return torch, aligner


def _engine_versions() -> dict[str, str | None]:
    return {
        "qwen-asr": _version("qwen-asr"),
        "transformers": _version("transformers"),
        "torch": _version("torch"),
    }


def _release(torch, *objects) -> None:
    for obj in objects:
        try:
            del obj
        except Exception:
            pass
    gc.collect()
    try:
        if torch is not None and torch.cuda.is_available():
            torch.cuda.empty_cache()
    except Exception:
        pass


# ---------------------------------------------------------------------------
# 子命令实现
# ---------------------------------------------------------------------------

def _check_paths(args, *, need_script: bool) -> tuple[Path, Path, Path | None]:
    input_path = Path(args.input).expanduser().resolve()
    if not input_path.is_file():
        raise CliError(f"输入文件不存在：{input_path}")
    out_path = Path(args.out).expanduser().resolve()
    if out_path.exists() and out_path.is_dir():
        raise CliError(f"--out 指向的是目录而不是文件：{out_path}")
    try:
        out_path.parent.mkdir(parents=True, exist_ok=True)
    except Exception as exc:
        raise CliError(f"无法创建输出目录 {out_path.parent}：{exc}")
    script_path: Path | None = None
    if need_script and getattr(args, "script", None):
        script_path = Path(args.script).expanduser().resolve()
        if not script_path.is_file():
            raise CliError(f"--script 文稿文件不存在：{script_path}")
    return input_path, out_path, script_path


def cmd_transcribe(args, t_start: float) -> dict[str, Any]:
    input_path, out_path, _ = _check_paths(args, need_script=False)
    asr_dir = _asr_model_dir(args)
    aligner_dir = _aligner_model_dir(args)
    _require_model_dir(asr_dir, "Qwen3-ASR")
    _require_model_dir(aligner_dir, "Qwen3-ForcedAligner")
    language = _normalize_language(args.language, for_aligner=False)

    torch = _import_torch()
    device = _resolve_device(torch, args.device)
    if device == "cpu":
        sys.stderr.write("警告：使用 CPU 运行 Qwen3-ASR-1.7B 会非常慢，建议使用 CUDA。\n")

    with tempfile.TemporaryDirectory(prefix="dsh_asr_") as tmp:
        wav = _decode_media(input_path, Path(tmp) / "audio_16k.wav")
        duration = _wav_duration(wav)

        _reset_peak(torch)
        t0 = time.perf_counter()
        torch, model = _load_asr_bundle(asr_dir, aligner_dir, device, args.max_new_tokens)
        load_seconds = round(time.perf_counter() - t0, 3)

        t0 = time.perf_counter()
        results = model.transcribe(audio=str(wav), language=language, return_time_stamps=True)
        asr_seconds = round(time.perf_counter() - t0, 3)
        if not results:
            raise CliError("ASR 未返回任何结果。")
        res = results[0]
        text = (res.text or "").strip()
        if not text:
            raise CliError(
                "未识别到语音内容（音频可能为静音，或语言设置不正确）。",
                hint="可尝试省略 --language / 传 auto 自动检测语言。",
            )
        detected = getattr(res, "language", "") or language or ""
        items = _extract_items(getattr(res, "time_stamps", None))

        if items:
            effective_lang = language or str(detected).split(",")[0].strip() or None
            max_chars = _auto_max_chars(effective_lang, args.max_line_chars)
            cues = split_text_to_cues(text, max_chars, effective_lang)
            timed, mapping, warnings = _build_timed_cues(cues, items, duration)
        else:
            warnings = ["ASR 未返回词级时间戳，已退化为整段字幕（0 → 音频结尾）。"]
            mapping = "none"
            timed = [{"index": 1, "start": 0.0, "end": round(duration, 3), "text": text}]

        payload: dict[str, Any] = {
            "ok": True,
            "cmd": "transcribe",
            "input": str(input_path),
            "out": str(out_path),
            "text": text,
            "language": detected or language,
            "requested_language": language,
            "duration_seconds": round(duration, 3),
            "segments": [
                {"index": c["index"], "start": c["start"], "end": c["end"], "text": c["text"]}
                for c in timed
            ],
            "tokens": items,
            "tokens_count": len(items),
            "segment_mapping": mapping,
            "model": str(asr_dir),
            "aligner_model": str(aligner_dir),
            "device": device,
            "engine_versions": _engine_versions(),
            "load_seconds": load_seconds,
            "asr_seconds": asr_seconds,
            "created_at": _now_iso(),
        }
        if warnings:
            payload["warnings"] = warnings
        _fill_vram(payload, torch)
        payload["elapsed_seconds"] = round(time.perf_counter() - t_start, 3)
        _release(torch, model)

    try:
        out_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    except Exception as exc:
        raise CliError(f"无法写入 JSON 结果文件 {out_path}：{exc}")

    summary = {k: v for k, v in payload.items() if k not in ("tokens",)}
    summary["tokens_saved_to"] = str(out_path)
    return summary


def cmd_subtitles(args, t_start: float) -> dict[str, Any]:
    input_path, out_path, script_path = _check_paths(args, need_script=True)
    aligner_dir = _aligner_model_dir(args)
    _require_model_dir(aligner_dir, "Qwen3-ForcedAligner")

    warnings: list[str] = []
    if script_path is not None:
        # ---- 文稿强制对齐：不加载 / 不运行 ASR 识别 ----
        language = _normalize_language(args.language, for_aligner=True)
        if language is None:
            raise CliError(
                "使用 --script 强制对齐时必须明确指定 --language（默认 Chinese）。",
                hint="可选：" + " / ".join(sorted(ALIGNER_LANGUAGES)),
            )
        torch = _import_torch()
        device = _resolve_device(torch, args.device)
        if device == "cpu":
            sys.stderr.write("警告：使用 CPU 运行 ForcedAligner 会非常慢，建议使用 CUDA。\n")
        with tempfile.TemporaryDirectory(prefix="dsh_asr_") as tmp:
            wav = _decode_media(input_path, Path(tmp) / "audio_16k.wav")
            duration = _wav_duration(wav)
            if duration > MAX_FORCE_ALIGN_SECONDS:
                raise CliError(
                    f"使用 --script 对齐时音频时长 {duration:.1f}s 超过 ForcedAligner 单次上限（约 {int(MAX_FORCE_ALIGN_SECONDS)}s）。",
                    hint="请先把音视频切分为多段再分别对齐，或去掉 --script 改用 ASR 自动字幕（ASR 会自动分块）。",
                )
            script_text, script_encoding = _read_script(script_path)
            max_chars = _auto_max_chars(language, args.max_line_chars)
            cues = build_script_cues(script_text, max_chars, language)
            if not cues:
                raise CliError(f"文稿内容为空：{script_path}")
            align_text = "\n".join(cues)

            _reset_peak(torch)
            t0 = time.perf_counter()
            torch, aligner = _load_aligner_only(aligner_dir, device)
            load_seconds = round(time.perf_counter() - t0, 3)

            t0 = time.perf_counter()
            results = aligner.align(audio=str(wav), text=align_text, language=language)
            infer_seconds = round(time.perf_counter() - t0, 3)
            if not results:
                raise CliError("ForcedAligner 未返回任何对齐结果。")
            items = _extract_items(results[0])
            if not items:
                raise CliError(
                    "ForcedAligner 返回空时间戳（文稿可能为空，或文稿与音频完全不对应）。",
                )
            timed, mapping, map_warnings = _build_timed_cues(cues, items, duration)
            warnings.extend(map_warnings)
            if not timed:
                raise CliError("未能生成任何有效字幕条。")
            srt_text = _build_srt(timed, max_chars)
            try:
                out_path.write_text(srt_text, encoding="utf-8")
            except Exception as exc:
                raise CliError(f"无法写入 SRT 文件 {out_path}：{exc}")

            payload: dict[str, Any] = {
                "ok": True,
                "cmd": "subtitles",
                "mode": "forced_aligner",
                "input": str(input_path),
                "out": str(out_path),
                "script": str(script_path),
                "script_encoding": script_encoding,
                "language": language,
                "duration_seconds": round(duration, 3),
                "cues": len(timed),
                "tokens_count": len(items),
                "segment_mapping": mapping,
                "aligner_model": str(aligner_dir),
                "device": device,
                "engine_versions": _engine_versions(),
                "load_seconds": load_seconds,
                "infer_seconds": infer_seconds,
                "first_cue": timed[0],
                "last_cue": timed[-1],
                "created_at": _now_iso(),
            }
            if warnings:
                payload["warnings"] = warnings
            _fill_vram(payload, torch)
            payload["elapsed_seconds"] = round(time.perf_counter() - t_start, 3)
            _release(torch, aligner)
        return payload

    # ---- 无文稿：ASR 识别 + ForcedAligner 时间戳 ----
    asr_dir = _asr_model_dir(args)
    _require_model_dir(asr_dir, "Qwen3-ASR")
    language = _normalize_language(args.language, for_aligner=False)
    torch = _import_torch()
    device = _resolve_device(torch, args.device)
    if device == "cpu":
        sys.stderr.write("警告：使用 CPU 运行 Qwen3-ASR-1.7B 会非常慢，建议使用 CUDA。\n")
    with tempfile.TemporaryDirectory(prefix="dsh_asr_") as tmp:
        wav = _decode_media(input_path, Path(tmp) / "audio_16k.wav")
        duration = _wav_duration(wav)

        _reset_peak(torch)
        t0 = time.perf_counter()
        torch, model = _load_asr_bundle(asr_dir, aligner_dir, device, args.max_new_tokens)
        load_seconds = round(time.perf_counter() - t0, 3)

        t0 = time.perf_counter()
        results = model.transcribe(audio=str(wav), language=language, return_time_stamps=True)
        infer_seconds = round(time.perf_counter() - t0, 3)
        if not results:
            raise CliError("ASR 未返回任何结果。")
        res = results[0]
        text = (res.text or "").strip()
        if not text:
            raise CliError(
                "未识别到语音内容（音频可能为静音，或语言设置不正确）。",
                hint="可尝试省略 --language / 传 auto 自动检测语言。",
            )
        detected = getattr(res, "language", "") or language or ""
        items = _extract_items(getattr(res, "time_stamps", None))
        if not items:
            raise CliError(
                "ASR 识别完成但未返回时间戳，无法生成 SRT。",
                hint="请确认 ForcedAligner 模型完整；或提供 --script 走强制对齐。",
            )
        effective_lang = language or str(detected).split(",")[0].strip() or None
        max_chars = _auto_max_chars(effective_lang, args.max_line_chars)
        cues = split_text_to_cues(text, max_chars, effective_lang)
        timed, mapping, map_warnings = _build_timed_cues(cues, items, duration)
        warnings.extend(map_warnings)
        if not timed:
            raise CliError("未能生成任何有效字幕条。")
        srt_text = _build_srt(timed, max_chars)
        try:
            out_path.write_text(srt_text, encoding="utf-8")
        except Exception as exc:
            raise CliError(f"无法写入 SRT 文件 {out_path}：{exc}")

        payload = {
            "ok": True,
            "cmd": "subtitles",
            "mode": "asr",
            "input": str(input_path),
            "out": str(out_path),
            "language": detected or language,
            "requested_language": language,
            "duration_seconds": round(duration, 3),
            "cues": len(timed),
            "text": text,
            "tokens_count": len(items),
            "segment_mapping": mapping,
            "model": str(asr_dir),
            "aligner_model": str(aligner_dir),
            "device": device,
            "engine_versions": _engine_versions(),
            "load_seconds": load_seconds,
            "infer_seconds": infer_seconds,
            "first_cue": timed[0],
            "last_cue": timed[-1],
            "created_at": _now_iso(),
        }
        if warnings:
            payload["warnings"] = warnings
        _fill_vram(payload, torch)
        payload["elapsed_seconds"] = round(time.perf_counter() - t_start, 3)
        _release(torch, model)
    return payload


# ---------------------------------------------------------------------------
# argparse / main
# ---------------------------------------------------------------------------

def _add_common(sp: argparse.ArgumentParser) -> None:
    sp.add_argument("--input", required=True, help="输入音视频文件（wav/mp3/flac/m4a/mp4/mov/mkv/webm 等）")
    sp.add_argument("--out", required=True, help="输出文件（transcribe: .json；subtitles: .srt）")
    sp.add_argument("--language", default="Chinese",
                    help="语言，默认 Chinese；transcribe / 无文稿字幕可传 auto 自动检测")
    sp.add_argument("--model", default=None, help="ASR 模型目录（默认读 DSH_ASR_MODEL 或模型根目录）")
    sp.add_argument("--aligner-model", default=None, help="ForcedAligner 模型目录")
    sp.add_argument("--device", default=None, help="cuda:0 或 cpu（默认自动）")
    sp.add_argument("--max-new-tokens", type=int, default=2048,
                    help="ASR 最大生成 token 数（默认 2048；很长音频可增大）")
    sp.add_argument("--max-line-chars", type=int, default=0,
                    help="每条字幕最大字符数（默认中文 22 / 其他 42）")


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="asr_cli.py",
        description="DSH 视频生产线语音识别 / 字幕 CLI（Qwen3-ASR-1.7B + Qwen3-ForcedAligner-0.6B）。",
    )
    sub = ap.add_subparsers(dest="cmd", required=True)
    sp = sub.add_parser("transcribe", help="识别音频/视频并输出带分段的 JSON")
    _add_common(sp)
    sp = sub.add_parser("subtitles", help="生成 SRT 字幕（可用 --script 强制对齐）")
    _add_common(sp)
    sp.add_argument("--script", default=None,
                    help="给定文稿（txt）；提供时只用 ForcedAligner 对齐，不重新识别")
    return ap


def main(argv: list[str] | None = None) -> int:
    _reconfigure_stdio()
    parser = build_parser()
    args = parser.parse_args(argv)
    t_start = time.perf_counter()

    def _error_payload(exc: Exception, message: str) -> dict[str, Any]:
        out = getattr(args, "out", None)
        inp = getattr(args, "input", None)
        try:
            out_str = str(Path(out).expanduser().resolve()) if out else None
        except Exception:
            out_str = None
        try:
            inp_str = str(Path(inp).expanduser().resolve()) if inp else None
        except Exception:
            inp_str = None
        return {
            "ok": False,
            "cmd": getattr(args, "cmd", None),
            "input": inp_str,
            "out": out_str,
            "error": message,
            "error_type": type(exc).__name__,
            "elapsed_seconds": round(time.perf_counter() - t_start, 3),
        }

    try:
        if args.cmd == "transcribe":
            result = cmd_transcribe(args, t_start)
        elif args.cmd == "subtitles":
            result = cmd_subtitles(args, t_start)
        else:
            raise CliError(f"未知子命令：{args.cmd}")
        _emit(result)
        return 0
    except KeyboardInterrupt:
        sys.stderr.write("已中断（KeyboardInterrupt）。\n")
        _emit(_error_payload(KeyboardInterrupt(), "用户中断"))
        return 130
    except CliError as exc:
        sys.stderr.write(f"错误：{exc.message}\n")
        if exc.hint:
            sys.stderr.write(f"提示：{exc.hint}\n")
        if os.environ.get("DSH_ASR_DEBUG") == "1":
            traceback.print_exc(file=sys.stderr)
        _emit(_error_payload(exc, exc.message))
        return 1
    except Exception as exc:
        text_exc = str(exc)
        if "out of memory" in text_exc.lower():
            message = f"显存不足：{type(exc).__name__}: {text_exc}"
            hint = "请先释放显存（确认没有其他重任务占用 GPU），或缩短输入 / 分段处理。"
        else:
            message = f"未预期的错误：{type(exc).__name__}: {text_exc}"
            hint = "请确认使用 venv-asr 的 Python 运行；设置环境变量 DSH_ASR_DEBUG=1 可查看完整堆栈。"
        sys.stderr.write(f"错误：{message}\n提示：{hint}\n")
        if os.environ.get("DSH_ASR_DEBUG") == "1":
            traceback.print_exc(file=sys.stderr)
        _emit(_error_payload(exc, message))
        return 1


if __name__ == "__main__":
    sys.exit(main())
