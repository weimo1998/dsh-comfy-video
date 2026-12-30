#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""DSH 视频生产线 · 配音合成 CLI。

使用已安装 TTS 依赖的 Python 环境运行（建议单独的虚拟环境）：
    python tts_cli.py synth ...

支持的引擎：
    voxcpm  本地 VoxCPM2（主力，48kHz，支持音色描述 / 参考音频克隆 / instruct）
    dots    本地 dots.tts-soar（参考音频克隆；用于关键句 A/B）
    edge    微软 Edge 在线 TTS（草稿，需联网；不需要 GPU）

约定：
    * 标准输出最后一行永远是单行 JSON（ok=true/false + 结果或 error）。
    * 人类可读日志 / 错误信息写到 stderr（中文）。
    * 不依赖当前工作目录（cwd）；模型与程序路径均按脚本位置 / 环境变量解析。
    * 支持中文路径。
    * 本 CLI 不负责 GPU 互斥锁；GPU 推理前请由调用方执行
      gpu_lock.py acquire <label> --wait N，结束后 release。

环境变量覆盖：
    DSH_TTS_MODEL_ROOT          模型根目录（默认 ~/Videos/DSH-Video-Studio/models/tts）
    DSH_TTS_VOXCPM_MODEL        VoxCPM2 目录（默认 <root>\\VoxCPM2）
    DSH_TTS_DOTS_MODEL          dots.tts-soar 目录（默认 <root>\\dots.tts-soar）
    DSH_TTS_DEVICE              强制设备（cuda / cpu），默认自动
    DSH_TTS_DEBUG=1             出错时在 stderr 打印完整堆栈
"""
from __future__ import annotations

import argparse
import asyncio
import gc
import importlib.metadata as importlib_metadata
import json
import os
import random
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
from typing import Any

_OUTPUT_ROOT = Path(os.environ.get("DSH_VIDEO_OUTPUT_DIR") or (Path.home() / "Videos" / "DSH-Video-Studio"))
DEFAULT_MODEL_ROOT = _OUTPUT_ROOT / "models" / "tts"
SUPPORTED_ENGINES = ("voxcpm", "dots", "edge")
DEFAULT_VOICE = "zh-CN-XiaoxiaoNeural"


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
    return Path(os.environ.get("DSH_TTS_MODEL_ROOT", str(DEFAULT_MODEL_ROOT)))


def _engine_model_dir(engine: str) -> Path:
    env_key = {"voxcpm": "DSH_TTS_VOXCPM_MODEL", "dots": "DSH_TTS_DOTS_MODEL"}[engine]
    default_name = {"voxcpm": "VoxCPM2", "dots": "dots.tts-soar"}[engine]
    return Path(os.environ.get(env_key, str(_model_root() / default_name)))


def _require_model_dir(model_dir: Path, engine: str) -> None:
    if not model_dir.is_dir():
        raise CliError(
            f"{engine} 模型目录不存在：{model_dir}",
            hint="请确认模型已下载到该目录，或用环境变量覆盖模型路径（见 README）。",
        )
    weights = []
    for pattern in ("*.safetensors", "*.pth", "*.pt", "*.bin", "*.ckpt"):
        weights.extend(model_dir.glob(pattern))
    if not (model_dir / "config.json").is_file() or not weights:
        raise CliError(
            f"{engine} 模型目录不完整（缺少 config.json 或权重文件）：{model_dir}",
            hint="请重新用 modelscope download 下载模型，确认 snapshot 完整。",
        )


def _import_torch():
    try:
        import torch
    except Exception as exc:  # pragma: no cover - 依赖缺失时才会触发
        raise CliError(
            f"无法导入 torch：{type(exc).__name__}: {exc}",
            hint="请确认使用 venv-tts 的 Python 运行本脚本（不要用系统 Python 或 ComfyUI 的 venv）。",
        )
    return torch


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
            payload["peak_vram_reserved_gb"] = round(
                torch.cuda.max_memory_reserved() / 1024**3, 3
            )
    except Exception:
        pass


def _seed_all(torch, seed: int) -> None:
    import numpy as np

    random.seed(seed)
    np.random.seed(seed & 0xFFFFFFFF)
    torch.manual_seed(seed)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)


def _normalize_rate(rate: str | None) -> str:
    if rate is None:
        return "+0%"
    s = str(rate).strip()
    if s in ("", "0", "0%", "+0", "+0%"):
        return "+0%"
    if re.fullmatch(r"[+-]?\d+(?:\.\d+)?%", s):
        return s if s[0] in "+-" else "+" + s
    raise CliError(
        f"--rate 格式无效：{rate!r}",
        hint="请使用 +10%、-5% 或 +0% 这样的格式（仅 edge 引擎生效）。",
    )


# ---------------------------------------------------------------------------
# FFmpeg（来自 imageio-ffmpeg，保证不依赖 PATH）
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
        "未找到 FFmpeg，无法解码 / 转码 MP3。",
        hint="在 venv-tts 中安装：pip install imageio-ffmpeg",
    )


def _decode_to_wav(src: Path, dst: Path) -> Path:
    dst.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        _ffmpeg_exe(),
        "-nostdin",
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-i",
        str(src),
        "-vn",
        "-ac",
        "1",
        "-ar",
        "24000",
        "-c:a",
        "pcm_s16le",
        str(dst),
    ]
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if proc.returncode != 0 or not dst.is_file() or dst.stat().st_size == 0:
        tail = (proc.stderr or "").strip()[-500:]
        raise CliError(f"FFmpeg 解码失败（{src}）：{tail or '未知错误'}")
    return dst


def _wav_duration(path: Path) -> tuple[float, int]:
    try:
        with wave.open(str(path), "rb") as wf:
            rate = wf.getframerate()
            frames = wf.getnframes()
            return frames / float(rate), rate
    except Exception as exc:
        raise CliError(f"无法读取 WAV 文件（{path}）：{exc}")


# ---------------------------------------------------------------------------
# 引擎：VoxCPM2
# ---------------------------------------------------------------------------

def _synth_voxcpm(args, out_path: Path, payload: dict[str, Any], warnings: list[str],
                  text: str, ref_audio: str | None) -> None:
    model_dir = _engine_model_dir("voxcpm")
    _require_model_dir(model_dir, "voxcpm")
    payload["model"] = str(model_dir)
    payload["engine_version"] = _version("voxcpm")

    torch = _import_torch()
    device = os.environ.get("DSH_TTS_DEVICE") or (
        "cuda" if torch.cuda.is_available() else "cpu"
    )
    payload["device"] = device
    if device == "cpu":
        warnings.append("CUDA 不可用，VoxCPM2 在 CPU 上运行会非常慢。")

    t0 = time.perf_counter()
    from voxcpm import VoxCPM
    import numpy as np
    import soundfile as sf

    payload["import_seconds"] = round(time.perf_counter() - t0, 3)

    _reset_peak(torch)
    t0 = time.perf_counter()
    model = VoxCPM.from_pretrained(
        str(model_dir),
        load_denoiser=False,
        optimize=bool(args.optimize),
        device=device,
    )
    payload["load_seconds"] = round(time.perf_counter() - t0, 3)

    try:
        full_text = text
        desc_parts = [
            p.strip()
            for p in (args.speaker_desc, args.instruct)
            if p and str(p).strip()
        ]
        if desc_parts:
            # VoxCPM2 的音色设计 / 风格控制：把自然语言描述放在正文前的括号里
            full_text = "(" + "，".join(desc_parts) + ")" + text
        payload["effective_text"] = full_text

        gen_kwargs: dict[str, Any] = {
            "text": full_text,
            "cfg_value": float(args.cfg) if args.cfg is not None else 2.0,
            "inference_timesteps": int(args.steps) if args.steps else 10,
        }
        if ref_audio:
            gen_kwargs["reference_wav_path"] = ref_audio
        if args.ref_text and str(args.ref_text).strip():
            # 参考音频 + 精确文本：ultimate cloning（继续式克隆）
            gen_kwargs["prompt_wav_path"] = ref_audio
            gen_kwargs["prompt_text"] = str(args.ref_text).strip()

        if args.seed is not None:
            _seed_all(torch, int(args.seed))

        t0 = time.perf_counter()
        wav = model.generate(**gen_kwargs)
        payload["synth_seconds"] = round(time.perf_counter() - t0, 3)

        wav_arr = np.asarray(wav, dtype=np.float32).reshape(-1)
        if wav_arr.size == 0:
            raise CliError("VoxCPM2 返回了空音频。")
        sr = int(getattr(getattr(model, "tts_model", None), "sample_rate", 0) or 48000)
        sf.write(str(out_path), wav_arr, sr, subtype="PCM_16")
        payload["duration_seconds"] = round(wav_arr.size / float(sr), 3)
        payload["sample_rate"] = sr
    finally:
        _fill_vram(payload, torch)
        try:
            del model
        except Exception:
            pass
        gc.collect()
        try:
            if torch.cuda.is_available():
                torch.cuda.empty_cache()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# 引擎：dots.tts-soar
# ---------------------------------------------------------------------------

def _synth_dots(args, out_path: Path, payload: dict[str, Any], warnings: list[str],
                text: str, ref_audio: str | None) -> None:
    if (args.speaker_desc and str(args.speaker_desc).strip()) or (
        args.instruct and str(args.instruct).strip()
    ):
        raise CliError(
            "dots.tts-soar 是参考音频克隆模型，不支持用 --speaker-desc / --instruct 设计音色。",
            hint="请提供 --ref-audio（建议同时提供 --ref-text），或改用 voxcpm / edge 引擎。",
        )
    model_dir = _engine_model_dir("dots")
    _require_model_dir(model_dir, "dots")
    payload["model"] = str(model_dir)
    payload["engine_version"] = _version("dots.tts")

    torch = _import_torch()
    if not torch.cuda.is_available():
        raise CliError(
            "dots.tts-soar 需要可用的 CUDA 显卡，当前 torch.cuda.is_available() 为 False。",
            hint="请检查显卡驱动 / 是否误用了其他 venv；或者改用 edge 引擎。",
        )
    payload["device"] = "cuda"

    t0 = time.perf_counter()
    from dots_tts.runtime import DotsTtsRuntime
    import numpy as np
    import soundfile as sf

    payload["import_seconds"] = round(time.perf_counter() - t0, 3)

    _reset_peak(torch)
    t0 = time.perf_counter()
    load_kwargs: dict[str, Any] = {
        "precision": os.environ.get("DSH_TTS_PRECISION", "bfloat16")
    }
    if args.max_generate_length and int(args.max_generate_length) > 0:
        load_kwargs["max_generate_length"] = int(args.max_generate_length)
    runtime = DotsTtsRuntime.from_pretrained(str(model_dir), **load_kwargs)
    payload["load_seconds"] = round(time.perf_counter() - t0, 3)

    try:
        gen_kwargs: dict[str, Any] = {
            "text": text,
            "num_steps": int(args.steps) if args.steps else 10,
            "guidance_scale": float(args.cfg) if args.cfg is not None else 1.2,
        }
        if args.language:
            gen_kwargs["language"] = str(args.language)
        if ref_audio:
            gen_kwargs["prompt_audio_path"] = ref_audio
        if args.ref_text and str(args.ref_text).strip():
            gen_kwargs["prompt_text"] = str(args.ref_text).strip()
        if not ref_audio:
            warnings.append(
                "dots.tts-soar 未提供 --ref-audio，使用无参考的默认音色；正式配音建议提供参考音频。"
            )

        if args.seed is not None:
            _seed_all(torch, int(args.seed))

        t0 = time.perf_counter()
        result = runtime.generate(**gen_kwargs)
        payload["synth_seconds"] = round(time.perf_counter() - t0, 3)
        if not isinstance(result, dict) or "audio" not in result:
            raise CliError("dots.tts-soar 返回结果格式异常（缺少 audio 字段）。")
        audio = result["audio"]
        if hasattr(audio, "detach"):
            audio = audio.detach().float().cpu().numpy()
        audio = np.asarray(audio, dtype=np.float32).reshape(-1)
        if audio.size == 0:
            raise CliError("dots.tts-soar 返回了空音频。")
        sr = int(result.get("sample_rate") or getattr(runtime, "sample_rate", 48000))
        sf.write(str(out_path), audio, sr, subtype="PCM_16")
        payload["duration_seconds"] = round(audio.size / float(sr), 3)
        payload["sample_rate"] = sr
        if result.get("rtf") is not None:
            payload["reported_rtf"] = float(result["rtf"])
    finally:
        _fill_vram(payload, torch)
        try:
            del runtime
        except Exception:
            pass
        gc.collect()
        try:
            if torch.cuda.is_available():
                torch.cuda.empty_cache()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# 引擎：edge-tts（在线草稿）
# ---------------------------------------------------------------------------

async def _edge_save(text: str, voice: str, rate: str, dest: Path) -> None:
    try:
        import edge_tts
    except Exception as exc:
        raise CliError(
            f"无法导入 edge_tts：{type(exc).__name__}: {exc}",
            hint="请确认使用 venv-tts 的 Python 运行，且已安装 edge-tts>=7.4.3。",
        )
    last_exc: Exception | None = None
    for attempt in range(3):
        try:
            communicate = edge_tts.Communicate(text, voice, rate=rate)
            await communicate.save(str(dest))
            if dest.is_file() and dest.stat().st_size > 0:
                return
            last_exc = RuntimeError("Edge TTS 返回空文件")
        except Exception as exc:  # 网络抖动重试
            last_exc = exc
        if attempt < 2:
            await asyncio.sleep(1.5 * (attempt + 1))
    raise CliError(
        f"Edge TTS 合成失败（需要联网访问微软语音服务）：{type(last_exc).__name__}: {last_exc}",
        hint="请检查网络 / 代理后重试，或改用本地引擎 voxcpm / dots。",
    )


def _synth_edge(args, out_path: Path, payload: dict[str, Any], warnings: list[str],
                text: str, ref_audio: str | None) -> None:
    ignored: list[str] = []
    if args.speaker_desc:
        ignored.append("speaker-desc")
    if args.instruct:
        ignored.append("instruct")
    if ref_audio or args.ref_text:
        ignored.append("ref-audio/ref-text")
    if args.seed is not None:
        ignored.append("seed")
    if args.optimize:
        ignored.append("optimize")
    if ignored:
        warnings.append(
            "edge 引擎不支持以下参数，已忽略：" + "、".join(ignored) + "（多角色请用 --voice 区分）"
        )
    if args.cfg is not None or args.steps is not None or args.max_generate_length:
        warnings.append("edge 引擎不支持 --cfg/--steps/--max-generate-length，已忽略。")

    rate = _normalize_rate(args.rate)
    voice = str(args.voice or DEFAULT_VOICE).strip() or DEFAULT_VOICE
    payload["engine_version"] = _version("edge-tts")
    payload["model"] = "edge-tts (online Microsoft service)"
    payload["device"] = "online"
    payload["voice"] = voice
    payload["rate"] = rate

    t0 = time.perf_counter()
    if out_path.suffix.lower() == ".mp3":
        asyncio.run(_edge_save(text, voice, rate, out_path))
        payload["synth_seconds"] = round(time.perf_counter() - t0, 3)
        with tempfile.TemporaryDirectory(prefix="dsh_tts_") as tmp:
            probe = _decode_to_wav(out_path, Path(tmp) / "probe.wav")
            dur, sr = _wav_duration(probe)
        payload["duration_seconds"] = round(dur, 3)
        payload["sample_rate"] = sr
    elif out_path.suffix.lower() == ".wav":
        with tempfile.TemporaryDirectory(prefix="dsh_tts_") as tmp:
            mp3 = Path(tmp) / "edge.mp3"
            asyncio.run(_edge_save(text, voice, rate, mp3))
            payload["synth_seconds"] = round(time.perf_counter() - t0, 3)
            _decode_to_wav(mp3, out_path)
        dur, sr = _wav_duration(out_path)
        payload["duration_seconds"] = round(dur, 3)
        payload["sample_rate"] = sr
    else:
        raise CliError(
            f"edge 引擎仅支持 .mp3 或 .wav 输出，收到：{out_path.suffix or '（无扩展名）'}",
            hint="请把 --out 改成 *.mp3（草稿）或 *.wav。",
        )


# ---------------------------------------------------------------------------
# synth 子命令
# ---------------------------------------------------------------------------

def cmd_synth(args, t_start: float) -> dict[str, Any]:
    engine = str(args.engine).lower()
    if engine not in SUPPORTED_ENGINES:
        raise CliError(f"不支持的引擎：{args.engine}", hint="可选：voxcpm / dots / edge")

    text = str(args.text or "").strip()
    if not text:
        raise CliError("台词文本不能为空（--text）。")

    out_path = Path(args.out).expanduser().resolve()
    if out_path.exists() and out_path.is_dir():
        raise CliError(f"--out 指向的是目录而不是文件：{out_path}")
    try:
        out_path.parent.mkdir(parents=True, exist_ok=True)
    except Exception as exc:
        raise CliError(f"无法创建输出目录 {out_path.parent}：{exc}")

    suffix = out_path.suffix.lower()
    if engine in ("voxcpm", "dots") and suffix != ".wav":
        raise CliError(
            f"{engine} 引擎仅支持 WAV 输出，收到：{out_path.suffix or '（无扩展名）'}",
            hint="请把 --out 改成 .wav；需要 MP3 时可在合成后用 ffmpeg 转码。",
        )
    if engine == "edge" and suffix not in (".mp3", ".wav"):
        raise CliError(
            "edge 引擎仅支持 .mp3 或 .wav 输出。",
            hint="请把 --out 改成 *.mp3（草稿）或 *.wav。",
        )

    ref_audio: str | None = None
    if args.ref_audio:
        ref_path = Path(args.ref_audio).expanduser().resolve()
        if not ref_path.is_file():
            raise CliError(f"参考音频不存在：{ref_path}")
        ref_audio = str(ref_path)
    if args.ref_text and not ref_audio:
        raise CliError(
            "--ref-text 必须与 --ref-audio 一起使用。",
            hint="请提供 --ref-audio（参考音频路径）及对应文本 --ref-text。",
        )
    if args.seed is not None and int(args.seed) < 0:
        raise CliError("--seed 不能为负数。")

    warnings: list[str] = []
    payload: dict[str, Any] = {
        "ok": True,
        "cmd": "synth",
        "engine": engine,
        "out": str(out_path),
        "format": suffix.lstrip("."),
        "text": text,
        "language": args.language,
        "speaker_desc": args.speaker_desc,
        "instruct": args.instruct,
        "has_ref_audio": bool(ref_audio),
        "has_ref_text": bool(args.ref_text),
        "seed": args.seed,
        "created_at": _now_iso(),
    }
    if engine != "edge":
        payload["rate"] = None
        if str(args.rate or "").strip() not in ("", "0", "0%", "+0", "+0%"):
            warnings.append(f"--rate={args.rate} 仅对 edge 引擎生效，{engine} 已忽略。")
    if engine in ("voxcpm", "dots") and args.voice and args.voice != DEFAULT_VOICE:
        warnings.append(f"--voice 仅对 edge 引擎生效，{engine} 已忽略。")

    if engine == "voxcpm":
        _synth_voxcpm(args, out_path, payload, warnings, text, ref_audio)
    elif engine == "dots":
        _synth_dots(args, out_path, payload, warnings, text, ref_audio)
    else:
        _synth_edge(args, out_path, payload, warnings, text, ref_audio)

    if not out_path.is_file() or out_path.stat().st_size == 0:
        raise CliError(f"合成结束但输出文件不存在或为空：{out_path}")

    payload["out_size_bytes"] = out_path.stat().st_size
    elapsed = time.perf_counter() - t_start
    payload["elapsed_seconds"] = round(elapsed, 3)
    dur = payload.get("duration_seconds")
    synth = payload.get("synth_seconds")
    if synth is not None and isinstance(dur, (int, float)) and dur > 0:
        payload["rtf"] = round(float(synth) / float(dur), 3)
    if warnings:
        payload["warnings"] = warnings
    return payload


# ---------------------------------------------------------------------------
# argparse / main
# ---------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="tts_cli.py",
        description="DSH 视频生产线配音合成 CLI（voxcpm / dots / edge）。",
    )
    sub = ap.add_subparsers(dest="cmd", required=True)
    sp = sub.add_parser("synth", help="合成一段语音并输出 WAV / MP3")
    sp.add_argument("--engine", required=True, choices=SUPPORTED_ENGINES,
                    help="voxcpm=本地主力；dots=本地参考音频克隆（A/B）；edge=在线草稿")
    sp.add_argument("--text", required=True, help="要朗读的台词文本")
    sp.add_argument("--out", required=True,
                    help="输出文件路径：voxcpm/dots 用 .wav；edge 用 .mp3 或 .wav")
    sp.add_argument("--language", default=None, help="语言标签（如 Chinese / English），记录并传给支持的引擎")
    sp.add_argument("--speaker-desc", default=None,
                    help="音色/角色描述（voxcpm：作为括号前缀做 Voice Design）")
    sp.add_argument("--ref-audio", default=None, help="参考音频路径（voxcpm 克隆 / dots 克隆）")
    sp.add_argument("--ref-text", default=None, help="参考音频对应的精确文本（需与 --ref-audio 同用）")
    sp.add_argument("--instruct", default=None, help="风格/情绪/语速指令（voxcpm：括号前缀）")
    sp.add_argument("--rate", default="0", help="语速（仅 edge 生效），如 0、+10%%、-5%%")
    sp.add_argument("--voice", default=DEFAULT_VOICE,
                    help=f"edge 音色名（默认 {DEFAULT_VOICE}）")
    sp.add_argument("--seed", type=int, default=None, help="随机种子（voxcpm / dots 可复现尝试）")
    sp.add_argument("--steps", type=int, default=None, help="推理步数（voxcpm 默认 10；dots 默认 10）")
    sp.add_argument("--cfg", type=float, default=None,
                    help="voxcpm cfg_value 默认 2.0；dots guidance_scale 默认 1.2")
    sp.add_argument("--max-generate-length", type=int, default=0,
                    help="dots 最大音频 patch 数（库默认 500；长台词可增大）")
    sp.add_argument("--optimize", action="store_true",
                    help="voxcpm 启用 torch.compile（需要 triton，Windows 上通常不可用）")
    return ap


def main(argv: list[str] | None = None) -> int:
    _reconfigure_stdio()
    parser = build_parser()
    args = parser.parse_args(argv)
    t_start = time.perf_counter()

    def _error_payload(exc: Exception, message: str) -> dict[str, Any]:
        base: dict[str, Any] = {
            "ok": False,
            "cmd": getattr(args, "cmd", None),
            "engine": getattr(args, "engine", None),
            "out": str(Path(getattr(args, "out", "")).expanduser().resolve())
            if getattr(args, "out", None)
            else None,
            "error": message,
            "error_type": type(exc).__name__,
            "elapsed_seconds": round(time.perf_counter() - t_start, 3),
        }
        return base

    try:
        if args.cmd == "synth":
            result = cmd_synth(args, t_start)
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
        if os.environ.get("DSH_TTS_DEBUG") == "1":
            traceback.print_exc(file=sys.stderr)
        _emit(_error_payload(exc, exc.message))
        return 1
    except Exception as exc:
        text_exc = str(exc)
        if "out of memory" in text_exc.lower():
            message = f"显存不足：{type(exc).__name__}: {text_exc}"
            hint = ("请先释放显存（确认没有其他重任务占用 GPU），或缩短台词；"
                    "也可先用 edge 引擎出草稿。")
        else:
            message = f"未预期的错误：{type(exc).__name__}: {text_exc}"
            hint = "请确认使用 venv-tts 的 Python 运行；设置环境变量 DSH_TTS_DEBUG=1 可查看完整堆栈。"
        sys.stderr.write(f"错误：{message}\n提示：{hint}\n")
        if os.environ.get("DSH_TTS_DEBUG") == "1":
            traceback.print_exc(file=sys.stderr)
        _emit(_error_payload(exc, message))
        return 1


if __name__ == "__main__":
    sys.exit(main())
