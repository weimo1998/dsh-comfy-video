// Video model catalog for the local DSH ComfyUI plugin.
// Only model files that are actually used by the workflow builders belong here.

const HF = 'https://hf-mirror.com';

const H3_PRESETS = Object.freeze({
  draft: { width: 736, height: 416, frames: 124, fps: 24, description: 'H3 轻量档，约 5.17 秒（模型最短时长）' },
  standard: { width: 960, height: 544, frames: 124, fps: 24, description: '默认横屏，约 5.17 秒' },
  portrait: { width: 544, height: 960, frames: 124, fps: 24, description: '默认竖屏，约 5.17 秒' },
  long: { width: 960, height: 544, frames: 243, fps: 24, description: '横屏长片，约 10.13 秒' },
  long_portrait: { width: 544, height: 960, frames: 243, fps: 24, description: '竖屏长片，约 10.13 秒' },
  hd: { width: 1344, height: 768, frames: 124, fps: 24, description: 'H3 最高清横屏，约 5.17 秒（较慢）' },
  hd_portrait: { width: 768, height: 1344, frames: 124, fps: 24, description: 'H3 最高清竖屏，约 5.17 秒（较慢）' },
});

const LTX_PRESETS = Object.freeze({
  draft: { width: 768, height: 416, frames: 49, fps: 24, description: '快速草稿，约 2 秒（轻量）' },
  standard: { width: 960, height: 544, frames: 97, fps: 24, description: '默认横屏，约 4 秒' },
  portrait: { width: 544, height: 960, frames: 97, fps: 24, description: '默认竖屏，约 4 秒' },
  long: { width: 960, height: 544, frames: 241, fps: 24, description: '横屏长片，约 10 秒（较慢）' },
  long_portrait: { width: 544, height: 960, frames: 241, fps: 24, description: '竖屏长片，约 10 秒（较慢）' },
  hd: { width: 1920, height: 1088, frames: 97, fps: 24, description: '1080p 横屏，约 4 秒（明显更慢）' },
  hd_portrait: { width: 1088, height: 1920, frames: 97, fps: 24, description: '1080p 竖屏，约 4 秒（明显更慢）' },
});

const H3_SHARED_FILES = [
  {
    kind: 'text_encoders',
    fileName: 'qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors',
    bytes: 15687142551,
    url: `${HF}/Comfy-Org/MiniMax-H3/resolve/main/text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors`,
  },
  {
    kind: 'vae',
    fileName: 'minimax_h3_video_vae_int8_convrot.safetensors',
    bytes: 2811065184,
    url: `${HF}/Comfy-Org/MiniMax-H3/resolve/main/vae/minimax_h3_video_vae_int8_convrot.safetensors`,
  },
  {
    kind: 'vae',
    fileName: 'minimax_h3_audio_vae_fp32.safetensors',
    bytes: 605254808,
    url: `${HF}/Comfy-Org/MiniMax-H3/resolve/main/vae/minimax_h3_audio_vae_fp32.safetensors`,
  },
];

export const MODEL_CATALOG = Object.freeze({
  minimax_h3: Object.freeze({
    id: 'minimax_h3',
    title: 'MiniMax H3 原版（20步）',
    tier: '画质最佳',
    quality_rank: 1,
    summary: 'MiniMax H3 20步原版：原生画面+立体声音频，可按提示词生成对白/音效/配乐；768 短边，最高约 15 秒。',
    best_for: '画质优先、复杂提示词/多镜头、需要原生声音。16GB 下最慢。',
    audio: 'native stereo audio (32kHz)',
    audio_default: true,
    presets: H3_PRESETS,
    constraints: { fps: [24], minDim: 256, maxDim: 1344, maxPixels: 1344 * 768, frames: { offset: 5, step: 17, min: 124, max: 362 } },
    benchmark: '本机实测：960×544 / 124帧(5.17秒) / 20步 / 带音轨 = 142–160秒',
    files: Object.freeze([
      {
        kind: 'diffusion_models',
        fileName: 'minimax_h3_fl2va_pruned_int8_convrot.safetensors',
        bytes: 20970379616,
        url: `${HF}/Comfy-Org/MiniMax-H3/resolve/main/diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors`,
      },
      ...H3_SHARED_FILES,
    ]),
    installable: true,
  }),

  fast_h3_v2: Object.freeze({
    id: 'fast_h3_v2',
    title: 'FastH3 V2（8步 NVFP4）',
    tier: '速度与画质均衡',
    quality_rank: 2,
    summary: 'FastH3 8-Step V2 的 NVFP4 蒸馏版（RTX 50 系原生 FP4）：8步出片，原生音频；画质接近原版，明显更快。仅支持文生视频。',
    best_for: '日常高画质首选速度平衡；5–15 秒；原生音效。',
    audio: 'native stereo audio (32kHz)',
    audio_default: true,
    presets: H3_PRESETS,
    constraints: { fps: [24], minDim: 256, maxDim: 1344, maxPixels: 1344 * 768, frames: { offset: 5, step: 17, min: 124, max: 362 } },
    benchmark: '本机实测：960×544 / 124帧(5.17秒) / 8步 / 带音轨 = 36–38秒',
    files: Object.freeze([
      {
        kind: 'diffusion_models',
        fileName: 'fastvideo_fasth3_8step_v2_pruned_nvfp4.safetensors',
        bytes: 13612462670,
        url: `${HF}/FastVideo/FastVideo-FastH3-8-Step-V2-NVFP4-Comfy/resolve/main/diffusion_models/fastvideo_fasth3_8step_v2_pruned_nvfp4.safetensors`,
      },
      ...H3_SHARED_FILES,
    ]),
    installable: true,
  }),

  ltx25: Object.freeze({
    id: 'ltx25',
    title: 'LTX-2.5 22B 蒸馏版（NVFP4）',
    tier: '快速 / 短镜头 / 1080p',
    quality_rank: 3,
    summary: 'LTX-2.5 22B distilled（8步采样，支持音轨）：约 4 秒的 960×544 快出，也支持 1080p 与 25fps。',
    best_for: '2–4 秒短镜头、快速草稿、1080p/25fps、自定义大尺寸。',
    audio: 'LTX generated audio (AAC 48kHz)',
    audio_default: false,
    presets: LTX_PRESETS,
    constraints: { fps: [24, 25], minDim: 256, maxDim: 1920, maxPixels: 1920 * 1088, frames: { offset: 1, step: 8, min: 9, max: 241 } },
    benchmark: '本机实测：960×544 / 97帧(4.04秒) / 8步 / 带音轨 = 39–54秒',
    files: Object.freeze([
      { kind: 'diffusion_models', fileName: 'ltx-2.5-22b-distilled-transformer-nvfp4.safetensors', bytes: 18721548408, url: null },
      { kind: 'text_encoders', fileName: 'gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors', bytes: 15372969374, url: null },
      { kind: 'vae', fileName: 'ltx-2.5-video-vae-bf16.safetensors', bytes: 1472223346, url: null },
      { kind: 'checkpoints', fileName: 'ltx-2.5-audio-vae-bf16.safetensors', bytes: 364866540, url: null },
    ]),
    // The Lightricks repo is gated (403 on hf-mirror), so LTX cannot be
    // auto-downloaded without a token. It is already installed on this machine.
    installable: false,
  }),
});

// Highest quality first. "auto" walks this list and takes the first model
// that can satisfy the requested duration, fps and resolution.
export const MODEL_PRIORITY = Object.freeze(['minimax_h3', 'fast_h3_v2', 'ltx25']);
export const MODEL_IDS = MODEL_PRIORITY;
export const LTX_AUDIO_VERIFIED_FRAMES = new Set([97, 241]);
