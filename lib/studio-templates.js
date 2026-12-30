// Studio templates: parameterized ComfyUI API workflows for all video-production
// capabilities already installed on this machine.
//
// Template metadata is consumed by the tool schema/catalog; build(ctx) returns a
// complete API-format prompt dict. ctx = { args, assets, jobId, prompt (cloned JSON) }.
//
// Asset keys are uploaded to ComfyUI first and replaced by the input filename:
//   first_frame, last_frame, reference_images[] (or single), control_video,
//   reference_image, video.
//
// Numbers in args are already resolved (frames/fps/seed/width/height) by
// StudioService.resolveTemplateArgs before build() runs.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_DIR = path.resolve(HERE, '..');
const API_DIR = path.join(PLUGIN_DIR, 'workflows', 'api');

const loadPrompt = (fileName) => {
  const file = path.join(API_DIR, fileName);
  if (!fs.existsSync(file)) throw new Error(`缺少 API 工作流模板文件：${file}`);
  const parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
  const prompt = parsed.prompt ?? parsed;
  if (!prompt || typeof prompt !== 'object') throw new Error(`工作流模板格式不正确：${file}`);
  return prompt;
};

export const H3_CONSTRAINTS = Object.freeze({
  fps: 24,
  defaultWidth: 960,
  defaultHeight: 544,
  defaultFrames: 124,
  framesRule: { offset: 5, step: 17, min: 124, max: 362 },
  snap: 32,
  minDim: 256,
  maxDim: 1344,
  maxPixels: 1344 * 768,
  audio: true,
});

export const HUNYUAN_CONSTRAINTS = Object.freeze({
  fps: 24,
  defaultWidth: 1280,
  defaultHeight: 720,
  defaultFrames: 121,
  framesRule: { offset: 1, step: 4, min: 45, max: 241 },
  snap: 0,
  minDim: 256,
  maxDim: 1920,
  maxPixels: 1920 * 1088,
  audio: false,
});

export const WAN22_CONSTRAINTS = Object.freeze({
  fps: 24,
  defaultWidth: 1280,
  defaultHeight: 704,
  defaultFrames: 121,
  framesRule: { offset: 1, step: 4, min: 49, max: 161 },
  snap: 0,
  minDim: 256,
  maxDim: 1920,
  maxPixels: 1920 * 1088,
  audio: false,
});

export const VACE_CONSTRAINTS = Object.freeze({
  fps: 16,
  defaultWidth: 720,
  defaultHeight: 720,
  defaultFrames: 81,
  framesRule: { offset: 1, step: 4, min: 17, max: 161 },
  snap: 0,
  minDim: 256,
  maxDim: 1920,
  maxPixels: 1920 * 1088,
  audio: false,
});

function assertNode(wf, id) {
  if (!wf[id] || !wf[id].inputs) throw new Error(`工作流模板缺少节点 ${id}`);
  return wf[id].inputs;
}

function attachAudio(wf, audioEnabled) {
  if (audioEnabled) return;
  delete wf['12'];
  if (wf['13']?.inputs) delete wf['13'].inputs.audio;
}

function setSaveVideo(wf, saveId, jobId) {
  assertNode(wf, saveId).filename_prefix = `comfy_video/${jobId}`;
  if (assertNode(wf, saveId).format !== undefined) assertNode(wf, saveId).format = 'mp4';
}

// ---------------------------------------------------------------------------
// H3 builders (20-step original models; T2V already lives in comfy-client.js)
// ---------------------------------------------------------------------------

function buildH3Conditioning({ first, last, references = [], prompt, width, height, frames, seed, steps, audio, jobId }) {
  const wf = {
    '1': { class_type: 'UNETLoader', inputs: { unet_name: references.length > 0 ? 'minimax_h3_ref2va_pruned_int8_convrot.safetensors' : 'minimax_h3_fl2va_pruned_int8_convrot.safetensors', weight_dtype: 'default' } },
    '2': { class_type: 'CLIPLoader', inputs: { clip_name: 'qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors', type: 'minimax', device: 'default' } },
    '3': { class_type: 'VAELoader', inputs: { vae_name: 'minimax_h3_video_vae_int8_convrot.safetensors' } },
    '4': { class_type: 'VAELoader', inputs: { vae_name: 'minimax_h3_audio_vae_fp32.safetensors' } },
    '6': { class_type: 'BasicGuider', inputs: { model: ['1', 0], conditioning: ['5', 0] } },
    '7': { class_type: 'BasicScheduler', inputs: { model: ['1', 0], scheduler: 'simple', steps: steps ?? 20, denoise: 1.0 } },
    '8': { class_type: 'KSamplerSelect', inputs: { sampler_name: 'res_multistep' } },
    '9': { class_type: 'RandomNoise', inputs: { noise_seed: seed } },
    '10': { class_type: 'SamplerCustomAdvanced', inputs: { noise: ['9', 0], guider: ['6', 0], sampler: ['8', 0], sigmas: ['7', 0], latent_image: ['5', 1] } },
    '11': { class_type: 'VAEDecode', inputs: { samples: ['10', 0], vae: ['3', 0] } },
    '13': { class_type: 'CreateVideo', inputs: { images: ['11', 0], fps: 24.0 } },
    '14': { class_type: 'SaveVideo', inputs: { video: ['13', 0], filename_prefix: `comfy_video/${jobId}`, format: 'mp4', codec: 'auto' } },
  };
  if (audio) {
    wf['12'] = { class_type: 'VAEDecodeAudio', inputs: { samples: ['10', 0], vae: ['4', 0] } };
    wf['13'].inputs.audio = ['12', 0];
  }
  if (references.length > 0) {
    const inputs = { clip: ['2', 0], prompt, width, height, length: frames, ref_image_size: 'match', vae: ['3', 0], audio_vae: ['4', 0] };
    references.forEach((name, index) => {
      const id = `${30 + index}`;
      wf[id] = { class_type: 'LoadImage', inputs: { image: name } };
      inputs[`ref_images.ref_image_${index}`] = [id, 0];
    });
    wf['5'] = { class_type: 'MiniMaxH3ReferenceToVideo', inputs };
  } else {
    const inputs = { clip: ['2', 0], vae: ['3', 0], prompt, width, height, length: frames };
    if (first) {
      wf['30'] = { class_type: 'LoadImage', inputs: { image: first } };
      inputs.first_frame = ['30', 0];
    }
    if (last) {
      wf['31'] = { class_type: 'LoadImage', inputs: { image: last } };
      inputs.last_frame = ['31', 0];
    }
    wf['5'] = { class_type: 'MiniMaxH3ImageToVideo', inputs };
  }
  return wf;
}

function buildH3T2V({ prompt, width, height, frames, seed, audio, jobId }) {
  return buildH3Conditioning({ prompt, width, height, frames, seed, audio, jobId, steps: 20 });
}

// ---------------------------------------------------------------------------
// Converted-workflow patchers
// ---------------------------------------------------------------------------

function buildHyperFlow(which, ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt(`hyperflow_${which}.json`));
  const main = assertNode(wf, '5');
  main.prompt = args.prompt;
  main.width = args.width;
  main.height = args.height;
  main.length = args.frames;
  assertNode(wf, '6').steps = args.steps ?? (which === 'max' ? 4 : 8);
  assertNode(wf, '8').noise_seed = args.seed;
  if (assertNode(wf, '13').fps !== undefined) assertNode(wf, '13').fps = args.fps;
  setSaveVideo(wf, '14', jobId);
  if (which === 'i2v') {
    assertNode(wf, '20').image = assets.first_frame;
  } else if (which === 'flf') {
    assertNode(wf, '20').image = assets.first_frame;
    assertNode(wf, '21').image = assets.last_frame;
  } else if (which === 'r2v') {
    const refs = assets.reference_images;
    assertNode(wf, '20').image = refs[0];
    if (refs[1]) assertNode(wf, '21').image = refs[1];
    else {
      delete wf['21'];
      delete main['ref_images.ref_image_1'];
    }
    main.ref_image_size = 'match';
  }
  attachAudio(wf, args.audio);
  return wf;
}

function buildFastH3OmniRef(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('fasth3_r2v_omniref.json'));
  const refNode = assertNode(wf, '136');
  const refs = assets.reference_images;
  assertNode(wf, '137').image = refs[0];
  refs.slice(1).forEach((name, i) => {
    const id = `90${i + 1}`;
    wf[id] = { class_type: 'LoadImage', inputs: { image: name } };
    refNode[`ref_images.ref_image_${i + 1}`] = [id, 0];
  });
  assertNode(wf, '138').value = args.prompt;
  refNode.width = args.width;
  refNode.height = args.height;
  refNode.length = args.frames;
  refNode.ref_image_size = args.ref_image_size ?? 'match';
  assertNode(wf, '129').noise_seed = args.seed;
  assertNode(wf, '130').fps = args.fps;
  assertNode(wf, '92').filename_prefix = `comfy_video/${jobId}`;
  assertNode(wf, '92').format = 'mp4';
  if (assertNode(wf, '92').codec !== undefined) assertNode(wf, '92').codec = 'auto';
  if (!args.audio) {
    delete wf['121'];
    delete assertNode(wf, '130').audio;
  }
  return wf;
}

function buildHunyuanT2V(ctx) {
  const { args, jobId } = ctx;
  const wf = structuredClone(loadPrompt('hunyuan15_t2v.json'));
  assertNode(wf, '44').text = args.prompt;
  assertNode(wf, '93').text = args.negativePrompt ?? '';
  Object.assign(assertNode(wf, '124'), { width: args.width, height: args.height, length: args.frames, batch_size: 1 });
  assertNode(wf, '129').noise_seed = args.seed;
  assertNode(wf, '128').steps = args.steps ?? 20;
  assertNode(wf, '101').fps = args.fps;
  assertNode(wf, '102').filename_prefix = `comfy_video/${jobId}`;
  assertNode(wf, '102').format = 'mp4';
  if (assertNode(wf, '102').codec !== undefined) assertNode(wf, '102').codec = 'h264';
  return wf;
}

function buildWan22I2V(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('wan22_5b_i2v.json'));
  assertNode(wf, '56').image = assets.first_frame;
  assertNode(wf, '6').text = args.prompt;
  assertNode(wf, '7').text = args.negativePrompt ?? '';
  Object.assign(assertNode(wf, '55'), { width: args.width, height: args.height, length: args.frames, batch_size: 1 });
  Object.assign(assertNode(wf, '3'), { seed: args.seed, steps: args.steps ?? 20, cfg: args.cfg ?? 5 });
  assertNode(wf, '57').fps = args.fps;
  assertNode(wf, '58').filename_prefix = `comfy_video/${jobId}`;
  assertNode(wf, '58').format = 'mp4';
  if (assertNode(wf, '58').codec !== undefined) assertNode(wf, '58').codec = 'auto';
  return wf;
}

function buildVaceV2V(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('wan21_vace_v2v.json'));
  assertNode(wf, '145').file = assets.control_video;
  if (assets.reference_image) assertNode(wf, '134').image = assets.reference_image;
  else {
    delete wf['134'];
    delete assertNode(wf, '49').reference_image;
  }
  assertNode(wf, '6').text = args.prompt;
  assertNode(wf, '7').text = args.negativePrompt ?? '';
  Object.assign(assertNode(wf, '49'), { width: args.width, height: args.height, length: args.frames, batch_size: 1, strength: args.strength ?? 1 });
  Object.assign(assertNode(wf, '3'), { seed: args.seed, steps: args.steps ?? 4, cfg: args.cfg ?? 1 });
  assertNode(wf, '68').fps = args.fps;
  assertNode(wf, '114').filename_prefix = `comfy_video/${jobId}`;
  assertNode(wf, '114').format = 'mp4';
  if (assertNode(wf, '114').codec !== undefined) assertNode(wf, '114').codec = 'auto';
  return wf;
}

function buildAceMusic(ctx) {
  const { args, jobId } = ctx;
  const wf = structuredClone(loadPrompt('ace_step_music.json'));
  const enc = assertNode(wf, '94');
  enc.tags = args.prompt;
  enc.lyrics = args.lyrics ?? '';
  enc.seed = args.seed;
  enc.duration = args.duration;
  if (args.bpm !== undefined) enc.bpm = args.bpm;
  if (args.language !== undefined) enc.language = args.language;
  if (args.keyscale !== undefined) enc.keyscale = args.keyscale;
  if (args.timesignature !== undefined) enc.timesignature = String(args.timesignature);
  if (args.cfg_scale !== undefined) enc.cfg_scale = args.cfg_scale;
  Object.assign(assertNode(wf, '98'), { seconds: args.duration, batch_size: 1 });
  Object.assign(assertNode(wf, '3'), { seed: args.seed, steps: args.steps ?? 8, cfg: args.cfg ?? 1 });
  const save = assertNode(wf, '106');
  save.filename_prefix = `comfy_video/${jobId}`;
  save.format = args.format ?? 'flac';
  return wf;
}

function buildIdeogramT2I(ctx) {
  const { args, jobId } = ctx;
  const wf = structuredClone(loadPrompt('ideogram_t2i.json'));
  assertNode(wf, '5').value = args.prompt;
  assertNode(wf, '6').value = args.magic_prompt !== false;
  assertNode(wf, '7').seed = args.seed;
  assertNode(wf, '7').width = args.width;
  assertNode(wf, '7').height = args.height;
  assertNode(wf, '11').noise_seed = args.seed;
  assertNode(wf, '15').steps = args.steps;
  assertNode(wf, '15').width = args.width;
  assertNode(wf, '15').height = args.height;
  assertNode(wf, '17').width = args.width;
  assertNode(wf, '17').height = args.height;
  assertNode(wf, '18').filename_prefix = `comfy_video/${jobId}`;
  return wf;
}

function buildSeedVR2(ctx) {
  const { args, assets, jobId } = ctx;
  const unet = args.seedvr_model === '7b'
    ? 'seedvr2_7b_int8_convrot.safetensors'
    : 'seedvr2_3b_int8_convrot.safetensors';
  const wf = {
    '1': { class_type: 'LoadVideo', inputs: { file: assets.video } },
    '2': { class_type: 'GetVideoComponents', inputs: { video: ['1', 0] } },
    '3': { class_type: 'ResizeImageMaskNode', inputs: { input: ['2', 0], resize_type: 'scale by multiplier', 'resize_type.multiplier': args.multiplier, scale_method: 'lanczos' } },
    '4': { class_type: 'SeedVR2Preprocess', inputs: { resized_images: ['3', 0] } },
    '5': { class_type: 'VAELoader', inputs: { vae_name: 'seedvr2_ema_vae_fp16.safetensors' } },
    '6': { class_type: 'VAEEncodeTiled', inputs: { pixels: ['4', 0], vae: ['5', 0], tile_size: 512, overlap: 128, temporal_size: 64, temporal_overlap: 8 } },
    '7': { class_type: 'UNETLoader', inputs: { unet_name: unet, weight_dtype: 'default' } },
    '14': { class_type: 'SeedVR2TemporalChunk', inputs: { latent: ['6', 0], temporal_overlap: args.overlap, chunking_mode: 'auto' } },
    '8': { class_type: 'SeedVR2Conditioning', inputs: { model: ['7', 0], vae_conditioning: ['14', 0] } },
    '9': { class_type: 'KSampler', inputs: { model: ['7', 0], positive: ['8', 0], negative: ['8', 1], latent_image: ['14', 0], seed: args.seed, steps: 1, cfg: 1.0, sampler_name: 'euler', scheduler: 'simple', denoise: 1.0 } },
    '15': { class_type: 'SeedVR2TemporalMerge', inputs: { latents: ['9', 0], temporal_overlap: ['14', 1] } },
    '10': { class_type: 'VAEDecodeTiled', inputs: { samples: ['15', 0], vae: ['5', 0], tile_size: 512, overlap: 128, temporal_size: 64, temporal_overlap: 8 } },
    '11': { class_type: 'SeedVR2PostProcessing', inputs: { images: ['10', 0], original_resized_images: ['3', 0], color_correction_method: args.color } },
    '12': { class_type: 'CreateVideo', inputs: { images: ['11', 0], fps: ['2', 2], audio: ['2', 1] } },
    '13': { class_type: 'SaveVideo', inputs: { video: ['12', 0], filename_prefix: `comfy_video/${jobId}`, format: 'mp4', codec: 'auto' } },
  };
  if (!args.keep_audio) delete wf['12'].inputs.audio;
  return wf;
}

function buildRife(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = {
    '1': { class_type: 'LoadVideo', inputs: { file: assets.video } },
    '2': { class_type: 'GetVideoComponents', inputs: { video: ['1', 0] } },
    '3': { class_type: 'FrameInterpolationModelLoader', inputs: { model_name: args.rife_model ?? 'rife_v4.26_heavy.safetensors' } },
    '4': { class_type: 'FrameInterpolate', inputs: { interp_model: ['3', 0], images: ['2', 0], multiplier: args.multiplier } },
    '5': { class_type: 'CreateVideo', inputs: { images: ['4', 0], fps: args.fps, audio: ['2', 1] } },
    '6': { class_type: 'SaveVideo', inputs: { video: ['5', 0], filename_prefix: `comfy_video/${jobId}`, format: 'mp4', codec: 'auto' } },
  };
  if (!args.keep_audio) delete wf['5'].inputs.audio;
  return wf;
}

function buildS2V(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('wan22_s2v_single.json'));
  assertNode(wf, '52').image = assets.reference_image;
  assertNode(wf, '58').audio = assets.input_audio;
  assertNode(wf, '6').text = args.prompt;
  if (args.negativePrompt) assertNode(wf, '7').text = args.negativePrompt;
  Object.assign(assertNode(wf, '93'), { width: args.width, height: args.height, length: args.frames, batch_size: 1 });
  Object.assign(assertNode(wf, '3'), { seed: args.seed, steps: args.steps ?? 4, cfg: args.cfg ?? 1 });
  assertNode(wf, '82').fps = args.fps;
  const save = assertNode(wf, '113');
  save.filename_prefix = `comfy_video/${jobId}`;
  save.format = 'mp4';
  if (save.codec !== undefined) save.codec = 'auto';
  return wf;
}

function buildS2VLong(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('wan22_s2v_long.json'));
  assertNode(wf, '52').image = assets.reference_image;
  assertNode(wf, '58').audio = assets.input_audio;
  assertNode(wf, '6').text = args.prompt;
  if (args.negativePrompt) assertNode(wf, '7').text = args.negativePrompt;
  assertNode(wf, '93').width = args.width;
  assertNode(wf, '93').height = args.height;
  for (const id of ['3', '79_ks', '85_ks']) {
    const node = assertNode(wf, id);
    node.steps = args.steps ?? 4;
    node.cfg = args.cfg ?? 1;
  }
  assertNode(wf, '3').seed = args.seed;
  assertNode(wf, '79_ks').seed = (args.seed + 1) % 2147483647;
  assertNode(wf, '85_ks').seed = (args.seed + 2) % 2147483647;
  assertNode(wf, '82').fps = args.fps;
  const save = assertNode(wf, '113');
  save.filename_prefix = `comfy_video/${jobId}`;
  save.format = 'mp4';
  if (save.codec !== undefined) save.codec = 'auto';
  return wf;
}

function buildInfiniteTalk(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('infinitetalk.json'));
  assertNode(wf, '11').image = assets.reference_image;
  assertNode(wf, '9').audio = assets.input_audio;
  assertNode(wf, '5').text = args.prompt;
  Object.assign(assertNode(wf, '12'), { width: args.width, height: args.height, length: args.frames });
  assertNode(wf, '14').steps = args.steps ?? 6;
  assertNode(wf, '15').cfg = args.cfg ?? 1;
  assertNode(wf, '16').noise_seed = args.seed;
  assertNode(wf, '19').fps = args.fps;
  const save = assertNode(wf, '20');
  save.filename_prefix = `comfy_video/${jobId}`;
  save.format = 'mp4';
  if (save.codec !== undefined) save.codec = 'auto';
  return wf;
}

function buildRelayVSR(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = {
    '1': { class_type: 'LoadVideo', inputs: { file: assets.video } },
    '2': { class_type: 'GetVideoComponents', inputs: { video: ['1', 0] } },
    '10': { class_type: 'UNETLoader', inputs: { unet_name: 'relayvsr_x2_lightx2v_int8_convrot.safetensors', weight_dtype: 'default' } },
    '11': { class_type: 'VAELoader', inputs: { vae_name: 'relayvsr_flash_vae_x2_fp32.safetensors' } },
    '3': { class_type: 'RelayVSRConditioning', inputs: { model: ['10', 0], images: ['2', 0] } },
    '4': { class_type: 'VSRDecode', inputs: { vae: ['11', 0], samples: ['3', 1], images: ['2', 0], detail: args.detail ?? 1.0 } },
    '5': { class_type: 'CreateVideo', inputs: { images: ['4', 0], fps: ['2', 2], audio: ['2', 1] } },
    '6': { class_type: 'SaveVideo', inputs: { video: ['5', 0], filename_prefix: `comfy_video/${jobId}`, format: 'mp4', codec: 'auto' } },
  };
  if (!args.keep_audio) delete wf['5'].inputs.audio;
  return wf;
}

// ---------------------------------------------------------------------------
// 3D builders (ComfyUI built-in 3D nodes; outputs are GLB / SPZ files)
// ---------------------------------------------------------------------------

function buildHunyuan3D21(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('hunyuan3d_2_1.json'));
  assertNode(wf, '2').image = assets.image;
  const ks = assertNode(wf, '7');
  ks.seed = args.seed;
  ks.steps = args.steps;
  assertNode(wf, '6').resolution = args.latent_resolution;
  assertNode(wf, '8').octree_resolution = args.octree_resolution;
  const vm = assertNode(wf, '9');
  vm.algorithm = args.algorithm;
  vm.threshold = args.threshold;
  assertNode(wf, '10').filename_prefix = `3d/${jobId}`;
  return wf;
}

function buildPixal3DTrellis(file, ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt(file));
  assertNode(wf, '122').image = assets.image;
  // Four stages, each with its own seed derived from the requested seed.
  ['3', '12', '18', '23'].forEach((id, index) => {
    assertNode(wf, id).seed = (args.seed + index) % 2147483647;
  });
  assertNode(wf, '9000322').filename_prefix = `3d/${jobId}`;
  return wf;
}

function buildTripoSplat(ctx) {
  const { args, assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('triposplat.json'));
  assertNode(wf, '1').image = assets.image;
  const ks = assertNode(wf, '13');
  ks.seed = args.seed;
  ks.steps = args.steps;
  const dec = assertNode(wf, '14');
  dec.num_gaussians = args.num_gaussians;
  dec.seed = (args.seed + 1) % 2147483647;
  assertNode(wf, '16').filename_prefix = `3d/${jobId}`;
  if (args.export_mesh === false) {
    delete wf['17'];
    delete wf['18'];
  } else {
    assertNode(wf, '18').filename_prefix = `3d/${jobId}_mesh`;
  }
  return wf;
}

function buildDirect3DV3(ctx) {
  const { assets, jobId } = ctx;
  const wf = structuredClone(loadPrompt('direct3d_v3.json'));
  assertNode(wf, '1').image = assets.front_image;
  assertNode(wf, '4').model_file = assets.mesh;
  assertNode(wf, '22').filename_prefix = `3d/${jobId}`;
  return wf;
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

const VIDEO_CAPS = {
  prompt: { type: 'string', required: true },
  seed: { type: 'integer' },
  audio: { type: 'boolean', description: '是否保留原生音轨（H3 系列支持）' },
  output_name: { type: 'string' },
  output_dir: { type: 'string' },
  wait_seconds: { type: 'number' },
};

export const STUDIO_TEMPLATES = Object.freeze({
  h3_i2v: {
    id: 'h3_i2v', title: 'MiniMax H3 图生视频（20步原版）', family: 'minimax_h3', kind: 'video',
    summary: 'H3 原版 20 步，使用第一帧图片生成 5–15 秒带原生音频的视频。画质最高、最慢。',
    assets: { first_frame: { required: true } },
    constraints: H3_CONSTRAINTS, defaultSteps: 20,
    build: (ctx) => buildH3Conditioning({ first: ctx.assets.first_frame, prompt: ctx.args.prompt, width: ctx.args.width, height: ctx.args.height, frames: ctx.args.frames, seed: ctx.args.seed, steps: ctx.args.steps, audio: ctx.args.audio, jobId: ctx.jobId }),
  },
  h3_flf: {
    id: 'h3_flf', title: 'MiniMax H3 首尾帧生视频（20步原版）', family: 'minimax_h3', kind: 'video',
    summary: 'H3 原版 20 步，给定第一帧和最后一帧，生成中间过渡（FLF2V），带原生音频。',
    assets: { first_frame: { required: true }, last_frame: { required: true } },
    constraints: H3_CONSTRAINTS, defaultSteps: 20,
    build: (ctx) => buildH3Conditioning({ first: ctx.assets.first_frame, last: ctx.assets.last_frame, prompt: ctx.args.prompt, width: ctx.args.width, height: ctx.args.height, frames: ctx.args.frames, seed: ctx.args.seed, steps: ctx.args.steps, audio: ctx.args.audio, jobId: ctx.jobId }),
  },
  h3_ref2v: {
    id: 'h3_ref2v', title: 'MiniMax H3 参考生视频 Ref2VA（20步原版）', family: 'minimax_h3', kind: 'video',
    summary: 'H3 参考权重：用 1–9 张参考图锁定人物/场景/风格，提示词中用 <Picture 1> 指代；20 步质量优先。',
    assets: { reference_images: { required: true, min: 1, max: 9 } },
    constraints: H3_CONSTRAINTS, defaultSteps: 20,
    build: (ctx) => buildH3Conditioning({ references: ctx.assets.reference_images, prompt: ctx.args.prompt, width: ctx.args.width, height: ctx.args.height, frames: ctx.args.frames, seed: ctx.args.seed, steps: ctx.args.steps, audio: ctx.args.audio, jobId: ctx.jobId }),
  },
  hyperflow_t2v: {
    id: 'hyperflow_t2v', title: 'HyperFlow H3 Flash 文生视频（4/6/8步 NVFP4）', family: 'hyperflow', kind: 'video',
    summary: 'HyperFlow H3 Flash 压缩版（接近 H3 画质、快数倍），原生音频。steps 默认 8（可选 4/6/8）。',
    assets: {}, constraints: H3_CONSTRAINTS, defaultSteps: 8,
    build: (ctx) => buildHyperFlow('t2v', ctx),
  },
  hyperflow_i2v: {
    id: 'hyperflow_i2v', title: 'HyperFlow H3 Flash 图生视频', family: 'hyperflow', kind: 'video',
    summary: 'HyperFlow 第一帧图生视频，原生音频，4/6/8 步。',
    assets: { first_frame: { required: true } },
    constraints: H3_CONSTRAINTS, defaultSteps: 8,
    build: (ctx) => buildHyperFlow('i2v', ctx),
  },
  hyperflow_flf: {
    id: 'hyperflow_flf', title: 'HyperFlow H3 Flash 首尾帧生视频', family: 'hyperflow', kind: 'video',
    summary: 'HyperFlow 首尾帧（FLF2V），原生音频，4/6/8 步。',
    assets: { first_frame: { required: true }, last_frame: { required: true } },
    constraints: H3_CONSTRAINTS, defaultSteps: 8,
    build: (ctx) => buildHyperFlow('flf', ctx),
  },
  hyperflow_r2v: {
    id: 'hyperflow_r2v', title: 'HyperFlow H3 Flash 参考图生视频', family: 'hyperflow', kind: 'video',
    summary: 'HyperFlow Ref2VA 参考图版本（1–2 张参考图），原生音频，4/6/8 步。',
    assets: { reference_images: { required: true, min: 1, max: 2 } },
    constraints: H3_CONSTRAINTS, defaultSteps: 8,
    build: (ctx) => buildHyperFlow('r2v', ctx),
  },
  fasth3_r2v: {
    id: 'fasth3_r2v', title: 'FastH3 OmniRef 参考图生视频（8步）', family: 'fasth3', kind: 'video',
    summary: 'FastH3 OmniRef：1–9 张参考图的快速参考生视频，8 步，shift 12/3 + VSA。',
    assets: { reference_images: { required: true, min: 1, max: 9 } },
    constraints: H3_CONSTRAINTS, defaultSteps: 8,
    build: buildFastH3OmniRef,
  },
  hunyuan15_t2v: {
    id: 'hunyuan15_t2v', title: 'HunyuanVideo 1.5 720p 文生视频', family: 'hunyuan', kind: 'video', constraints: HUNYUAN_CONSTRAINTS,
    summary: 'HunyuanVideo 1.5 720p T2V（无音频）。质量稳但较慢；用于风格/备选。',
    assets: {}, defaultSteps: 20, build: buildHunyuanT2V,
  },
  wan22_5b_i2v: {
    id: 'wan22_5b_i2v', title: 'Wan 2.2 TI2V-5B 图生视频', family: 'wan', kind: 'video', constraints: WAN22_CONSTRAINTS,
    summary: 'Wan 2.2 TI2V-5B 图生视频（无音频）；Apache 许可备用方案。',
    assets: { first_frame: { required: true } }, defaultSteps: 20, build: buildWan22I2V,
  },
  vace_v2v: {
    id: 'vace_v2v', title: 'Wan VACE 视频重演/重绘（v2v）', family: 'wan', kind: 'video', constraints: VACE_CONSTRAINTS,
    summary: 'Wan 2.1 VACE 14B 视频重演：control_video 驱动 + 参考图 + 提示词；4 步蒸馏。',
    assets: { control_video: { required: true }, reference_image: { required: false } }, defaultSteps: 4, build: buildVaceV2V,
  },
  ace_step_music: {
    id: 'ace_step_music', title: 'ACE-Step 1.5 音乐生成', family: 'audio', kind: 'audio',
    summary: 'ACE-Step 1.5 Turbo 音乐生成（tags/lyrics/duration），可产出配乐 BGM。',
    assets: {}, defaultSteps: 8, build: buildAceMusic,
  },
  ideogram_t2i: {
    id: 'ideogram_t2i', title: 'Ideogram 4.6 文生图（关键帧/海报，擅长文字）', family: 'image', kind: 'image',
    summary: '本地图像生成（12 步，默认 1920×1088，最高 16MP，支持文字排版与可选的 LLM 提示词扩写）；用于分镜关键帧、海报、参考图。',
    assets: {}, defaultSteps: 12, build: buildIdeogramT2I,
  },
  hunyuan3d_2_1: {
    id: 'hunyuan3d_2_1', title: 'Hunyuan3D 2.1 单图生 3D 白模（GLB）', family: 'hunyuan3d', kind: '3d',
    summary: '单张图片→几何网格 GLB（无贴图/白模）；默认 30 步、latent 4096、octree 256；本机 16GB 实测约 35 秒。需要 image。',
    assets: { image: { required: true } }, defaultSteps: 30, build: buildHunyuan3D21,
  },
  pixal3d: {
    id: 'pixal3d', title: 'Pixal3D 单图生 3D（PBR 贴图 GLB）', family: 'pixal3d', kind: '3d',
    summary: '单张图片→带 4K PBR 贴图的高精度 3D 网格 GLB（含 MoGe 视角估计、BiRefNet 抠图、UV 与贴图烘焙）；本机实测约 65 秒，VRAM 约 13.8GB。需要 image。',
    assets: { image: { required: true } }, defaultSteps: 12, build: (ctx) => buildPixal3DTrellis('pixal3d.json', ctx),
  },
  trellis2: {
    id: 'trellis2', title: 'TRELLIS.2 单图生 3D（PBR 贴图 GLB）', family: 'trellis2', kind: '3d',
    summary: 'TRELLIS.2 单图→带 4K PBR 贴图的高精度 3D 网格 GLB；与 Pixal3D 共用 VAEs/编码器/MoGe/BiRefNet；本机实测约 80 秒，VRAM 约 14.8GB。需要 image。',
    assets: { image: { required: true } }, defaultSteps: 12, build: (ctx) => buildPixal3DTrellis('trellis2.json', ctx),
  },
  triposplat: {
    id: 'triposplat', title: 'TripoSplat 单图生 3D 高斯泼溅（SPZ + 网格 GLB）', family: 'triposplat', kind: '3d',
    summary: '单张图片→3D 高斯泼溅 SPZ + 网格 GLB（风格化物体效果好）；默认 20 步、262144 个高斯；本机实测约 25 秒。需要 image。',
    assets: { image: { required: true } }, defaultSteps: 20, build: buildTripoSplat,
  },
  direct3d_v3: {
    id: 'direct3d_v3', title: 'Direct3D-V3 粗网格精修（GLB）', family: 'direct3d', kind: '3d',
    summary: '粗网格 + 正面图→细节精修后的白模 GLB（512→1024→1536 三阶段）；需先准备一个网格（GLB/GLTF/OBJ/STL）与对齐的正面图；本机实测约 95 秒。',
    assets: { mesh: { required: true }, front_image: { required: true } }, defaultSteps: 15, build: buildDirect3DV3,
  },
  seedvr2_upscale: {
    id: 'seedvr2_upscale', title: 'SeedVR2 视频超分/修复（3B / 7B int8）', family: 'enhance', kind: 'video',
    summary: '一步视频超分/修复：multiplier=2 时 960×544→1920×1088。必须开 TemporalChunk（模板已内置 auto）。',
    assets: { video: { required: true } }, constraints: { audio: true },
    build: buildSeedVR2,
  },
  rife_interpolate: {
    id: 'rife_interpolate', title: 'RIFE 插帧（2×/3×/4×）', family: 'enhance', kind: 'video',
    summary: 'RIFE v4.26 heavy 整数倍插帧；fps 需填目标帧率（如 24fps×2=48、25fps×2=50）。',
    assets: { video: { required: true } }, constraints: { audio: true }, build: buildRife,
  },
  relayvsr_upscale: {
    id: 'relayvsr_upscale', title: 'RelayVSR 2× 快速预览超分（实验）', family: 'enhance', kind: 'video',
    summary: 'RelayVSR 2× 一步蒸馏超分，速度极快（2s 约 4–10s）。⚠️ 本机实测输出明显发灰、低对比并可能出现伪影，仅用于快速预览，不要用于终稿；终稿请用 seedvr2_upscale。',
    assets: { video: { required: true } }, constraints: { audio: true }, build: buildRelayVSR,
  },
  wan22_s2v: {
    id: 'wan22_s2v', title: 'Wan 2.2-S2V 音频驱动口型（单段≈4.8秒）', family: 'wan_s2v', kind: 'video',
    summary: 'Wan 2.2-S2V-14B：参考图 + 语音音频（英文 wav2vec2 编码器）→ 说话/歌唱视频，16fps，默认 480×480、77 帧≈4.81 秒；4 步 LoRA 快速。音频时长应≈frames/16。',
    assets: { reference_image: { required: true }, input_audio: { required: true } },
    constraints: { fps: 16, defaultWidth: 480, defaultHeight: 480, defaultFrames: 77, framesRule: { offset: 1, step: 4, min: 49, max: 81 }, snap: 0, minDim: 256, maxDim: 1024, maxPixels: 1024 * 1024, audio: false },
    defaultSteps: 4, build: buildS2V,
  },
  wan22_s2v_long: {
    id: 'wan22_s2v_long', title: 'Wan 2.2-S2V 长段音频驱动（3 chunk≈14.9秒）', family: 'wan_s2v', kind: 'video',
    summary: 'Wan 2.2-S2V 官方 3-chunk 模板（默认 640×640，16fps，约 14.9 秒）；适合 12–15 秒语音/歌曲。宽高可改，音频时长应接近 14.9 秒。',
    assets: { reference_image: { required: true }, input_audio: { required: true } },
    defaultSteps: 4, build: buildS2VLong,
  },
  infinitetalk: {
    id: 'infinitetalk', title: 'InfiniteTalk 单说话人口型（中文语音）', family: 'infinitetalk', kind: 'video',
    summary: 'InfiniteTalk（Wan2.1 I2V 14B + multi patch + 中文 wav2vec2）：参考图 + 中文语音 → 25fps 说话视频，默认 480×832、81 帧≈3.24 秒，6 步。',
    assets: { reference_image: { required: true }, input_audio: { required: true } },
    constraints: { fps: 25, defaultWidth: 480, defaultHeight: 832, defaultFrames: 81, framesRule: { offset: 1, step: 4, min: 49, max: 161 }, snap: 0, minDim: 256, maxDim: 1024, maxPixels: 1024 * 1024, audio: false },
    defaultSteps: 6, build: buildInfiniteTalk,
  },
});

export const STUDIO_TEMPLATE_IDS = Object.freeze(Object.keys(STUDIO_TEMPLATES));

export function getStudioTemplate(id) {
  const template = STUDIO_TEMPLATES[id];
  if (!template) throw new Error(`未知 workflow 模板 "${id}"，可用：${STUDIO_TEMPLATE_IDS.join(', ')}`);
  return template;
}

export { buildH3T2V, loadPrompt };
