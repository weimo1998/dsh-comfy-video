// Local validation: plugin entry registers the expected tools/skill,
// model selection/constraints resolve correctly, and workflow builders produce
// the right API graphs (no server calls are made here).
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { apply } from '../index.js';
import { ComfyVideoService, resolveGenerationSpec, PRESETS, publicPresets, isTerminalStatus, MODEL_CATALOG, MODEL_PRIORITY } from '../lib/comfy-client.js';

const registeredTools = [];
const registeredSkills = [];
const ctx = {
  logger: { info() {}, warn() {} },
  tools: { register(tool) { registeredTools.push(tool); return () => {}; } },
  skills: { register(skill) { registeredSkills.push(skill); return () => {}; } },
};
apply(ctx, {});

assert.deepEqual(registeredTools.map((t) => t.name), [
  'video_project',
  'comfy_video_generate', 'comfy_video_wait', 'comfy_video_status', 'comfy_video_cancel', 'comfy_video_models', 'comfy_video_install_model',
  'comfy_video_workflow', 'comfy_video_templates',
  'ae_run', 'ps_run', 'premiere_run', 'blender_run', 'ue_run', 'c4d_run', 'jianying_run',
  'video_tts', 'video_asr',
]);
assert.equal(registeredSkills.length, 2);
assert.deepEqual(registeredSkills.map((s) => s.name), ['comfyui-video', 'video-production']);
assert.ok(registeredSkills[0].content.includes('comfy_video_generate'));
assert.ok(registeredSkills[1].content.includes('自动 `/grilling` 结果细节确认'));
for (const tool of registeredTools) {
  assert.equal(tool.parameters.type, 'object');
  assert.equal(typeof tool.execute, 'function');
  assert.equal(typeof tool.output.render, 'function');
  assert.equal(tool.output.schema.type, 'object');
}
const generate = registeredTools.find((t) => t.name === 'comfy_video_generate');
assert.deepEqual(generate.parameters.required, ['prompt']);
assert.ok(generate.parameters.properties.preset.enum.includes('standard'));
assert.ok(generate.parameters.properties.model.enum.includes('auto'));
assert.ok(generate.parameters.properties.model.enum.includes('minimax_h3'));
assert.ok(fs.existsSync(new URL('../workflows/ltx25_t2v.json', import.meta.url)));
assert.ok(fs.existsSync(new URL('../tools/hf-fetch.ps1', import.meta.url)));
assert.ok(fs.existsSync(new URL('../workflows/api/pixal3d.json', import.meta.url)));
assert.ok(Object.keys(PRESETS).length >= 5);

assert.deepEqual([...MODEL_PRIORITY], ['minimax_h3', 'fast_h3_v2', 'ltx25']);
assert.ok(MODEL_CATALOG.minimax_h3.files.length >= 4);
assert.equal(MODEL_CATALOG.minimax_h3.constraints.maxDim, 1344);

// Default auto: quality first -> MiniMax H3 base (20 steps, native audio, 5.17s @ standard).
const auto = resolveGenerationSpec({ prompt: 'test' });
assert.equal(auto.model, 'minimax_h3');
assert.equal(auto.modelRequested, 'auto');
assert.equal(auto.preset, 'standard');
assert.equal(auto.width, 960);
assert.equal(auto.height, 544);
assert.equal(auto.frames, 124);
assert.equal(auto.fps, 24);
assert.equal(auto.audio, true);
assert.equal(Math.round(auto.durationSeconds * 100) / 100, 5.17);
assert.equal(auto.waitSeconds, 30);
assert.ok(Number.isInteger(auto.seed));
assert.match(auto.modelReason, /auto/);

const ltx = resolveGenerationSpec({ prompt: 'test', model: 'ltx25' });
assert.equal(ltx.model, 'ltx25');
assert.equal(ltx.frames, 97);
assert.equal(ltx.audio, true);
assert.equal(Math.round(ltx.durationSeconds * 100) / 100, 4.04);

const best = resolveGenerationSpec({ prompt: 'test', model: 'best' });
assert.equal(best.model, 'minimax_h3');

// 4 seconds: H3 cannot fit within 0.5s (minimum 5.17s), auto falls back to LTX.
const fourSeconds = resolveGenerationSpec({ prompt: 'test', duration_seconds: 4 });
assert.equal(fourSeconds.model, 'ltx25');
assert.equal(fourSeconds.frames, 97);
assert.match(fourSeconds.modelReason, /ltx25/);
assert.match(fourSeconds.modelReason, /不满足|不适用/);

// 5 seconds: H3 base is preferred (124 frames = 5.17s).
const fiveSeconds = resolveGenerationSpec({ prompt: 'test', duration_seconds: 5 });
assert.equal(fiveSeconds.model, 'minimax_h3');
assert.equal(fiveSeconds.frames, 124);
assert.equal(fiveSeconds.audio, true);

// 15 seconds: only H3 family can satisfy (362 frames = 15.08s).
const fifteenSeconds = resolveGenerationSpec({ prompt: 'test', duration_seconds: 15 });
assert.equal(fifteenSeconds.model, 'minimax_h3');
assert.equal(fifteenSeconds.frames, 362);
assert.equal(fifteenSeconds.audio, true);

// draft and 25fps are explicit speed signals -> LTX first.
const draft = resolveGenerationSpec({ prompt: 'test', preset: 'draft' });
assert.equal(draft.model, 'ltx25');
assert.equal(draft.frames, 49);
assert.equal(draft.audio, false);
const fps25 = resolveGenerationSpec({ prompt: 'test', fps: 25 });
assert.equal(fps25.model, 'ltx25');

// 1080p: H3 rejects 1920-wide, auto falls back to LTX.
const wide = resolveGenerationSpec({ prompt: 'test', width: 1920, height: 1080 });
assert.equal(wide.model, 'ltx25');
assert.equal(wide.width, 1920);
assert.equal(wide.height, 1088);

// preset=hd resolves per model.
const hdH3 = resolveGenerationSpec({ prompt: 'test', preset: 'hd' });
assert.equal(hdH3.model, 'minimax_h3');
assert.equal(hdH3.width, 1344);
assert.equal(hdH3.height, 768);
assert.equal(hdH3.frames, 124);
const hdLtx = resolveGenerationSpec({ prompt: 'test', preset: 'hd', model: 'ltx25' });
assert.equal(hdLtx.width, 1920);
assert.equal(hdLtx.height, 1088);
assert.equal(hdLtx.frames, 97);

// explicit model constraints
const fast = resolveGenerationSpec({ prompt: 'test', model: 'fast_h3_v2' });
assert.equal(fast.model, 'fast_h3_v2');
assert.equal(fast.frames, 124);
assert.equal(resolveGenerationSpec({ prompt: 'test', model: 'fast_h3_v2', audio: false }).audio, false);
assert.equal(resolveGenerationSpec({ prompt: 'test', model: 'minimax_h3', frames: 243 }).audio, true);
assert.equal(resolveGenerationSpec({ prompt: 'test', model: 'ltx25', frames: 241 }).audio, true);
assert.equal(resolveGenerationSpec({ prompt: 'test', frames: 49, audio: false }).model, 'ltx25');
assert.equal(resolveGenerationSpec({ prompt: 'test', frames: 241 }).model, 'ltx25');

assert.throws(() => resolveGenerationSpec({ prompt: 'test', model: 'minimax_h3', duration_seconds: 4 }), /无法贴近/);
assert.throws(() => resolveGenerationSpec({ prompt: 'test', model: 'minimax_h3', frames: 97 }), /17/);
assert.throws(() => resolveGenerationSpec({ prompt: 'test', model: 'ltx25', frames: 124 }), /k×8/);
assert.throws(() => resolveGenerationSpec({ prompt: 'test', model: 'fast_h3_v2', width: 1920, height: 1080 }), /1344/);
assert.throws(() => resolveGenerationSpec({ prompt: 'test', frames: 100 }), /没有模型能满足/);
assert.throws(() => resolveGenerationSpec({ prompt: 'test', width: 1920, height: 1920 }), /没有模型能满足/);
assert.throws(() => resolveGenerationSpec({ prompt: 'test', duration_seconds: 16 }), /15\.1/);
assert.throws(() => resolveGenerationSpec({ prompt: '' }), /prompt/);
assert.throws(() => resolveGenerationSpec({ prompt: 'test', preset: 'nope' }), /未知 preset/);
assert.throws(() => resolveGenerationSpec({ prompt: 'test', output_name: '../escape.mp4' }), /文件名/);
assert.equal(isTerminalStatus('completed'), true);
assert.equal(isTerminalStatus('running'), false);
assert.ok(publicPresets('minimax_h3').find((p) => p.name === 'standard').duration_seconds === 5.17);

// Workflow builders (API graph shape; no execution).
const svc = new ComfyVideoService({}, { info() {}, warn() {} });
const ltxWf = svc._buildWorkflow(ltx, 'cv-test');
assert.equal(ltxWf['5'].inputs.text, 'test');
assert.equal(ltxWf['8'].inputs.length, 97);
assert.equal(ltxWf['8'].inputs.width, 960);
const h3Wf = svc._buildWorkflow(auto, 'cv-test');
assert.equal(h3Wf['5'].class_type, 'MiniMaxH3ImageToVideo');
assert.equal(h3Wf['7'].inputs.steps, 20);
assert.equal(h3Wf['5'].inputs.length, 124);
assert.equal(h3Wf['13'].inputs.audio[0], '12');
assert.equal(h3Wf['16'], undefined);
const fastWf = svc._buildWorkflow(fast, 'cv-test');
assert.equal(fastWf['1'].inputs.unet_name, 'fastvideo_fasth3_8step_v2_pruned_nvfp4.safetensors');
assert.equal(fastWf['7'].inputs.steps, 8);
assert.equal(fastWf['15'].class_type, 'MiniMaxH3SigmaShift');
assert.equal(fastWf['16'].inputs.attention, 'comfy kitchen attention');
assert.equal(fastWf['17'].inputs['selection.keep_percent'], 10.0);
assert.equal(fastWf['6'].inputs.model[0], '17');
const silentH3 = resolveGenerationSpec({ prompt: 'test', model: 'minimax_h3', audio: false });
const silentWf = svc._buildWorkflow(silentH3, 'cv-test');
assert.equal(silentWf['13'].inputs.audio, undefined);
assert.equal(silentWf['12'], undefined);

// Catalog shape is independent of whether models are installed locally.
const catalog = svc.catalogView({ includePresets: true });
assert.equal(catalog.models.length, 3);
for (const model of catalog.models) assert.equal(typeof model.installed, 'boolean');
assert.equal(catalog.models.find((m) => m.id === 'minimax_h3').presets.standard.frames, 124);

// Simulate a ComfyUI process that dies mid-job: wait must not throw a raw
// "fetch failed"; it marks the job failed with recovery guidance.
const now = new Date().toISOString();
const fake = Object.create(ComfyVideoService.prototype);
fake.jobs = new Map([['fake-job', {
  id: 'fake-job', promptId: 'fake-prompt', status: 'running', createdAt: now, updatedAt: now, completedAt: null,
  prompt: 'test', negativePrompt: '', preset: 'standard', width: 960, height: 544, frames: 97, fps: 24,
  seed: 1, audio: true, outputName: null, outputPath: null, outputFile: null, bytes: null, error: null,
}]]);
fake.refreshJob = async () => { throw new Error('fetch failed'); };
fake.serverHealth = async () => ({ running: false, url: 'http://127.0.0.1:8188', error: 'fetch failed' });
fake.persist = () => {};
fake.log = () => {};
const lost = await fake.waitForJob('fake-job', 1, {});
assert.equal(lost.status, 'failed');
assert.match(lost.error, /连接中断/);
assert.equal(lost.model, 'ltx25');

console.log(`OK: ${registeredTools.length} tools, ${registeredSkills.length} skills, 3 models, argument resolution + workflow builders passed.`);
