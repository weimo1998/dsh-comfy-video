#!/usr/bin/env node
// Finalize several generated shots into one 1080p 50/60fps delivery clip.
//
// Usage:
//   node tools/finalize-video.mjs <spec.json>
//
// spec.json:
// {
//   "shots": [
//     { "input": "C:/work/shot-01.mp4", "frames": 162 },
//     { "input": "C:/work/shot-02.mp4", "frames": 146 },
//     { "input": "C:/work/shot-03.mp4", "frames": 194 }
//   ],
//   "output": "C:/work/final-1080p50fps-10s.mp4",
//   "fps": 50,
//   "width": 1920,
//   "height": 1080,
//   "total_frames": 500
// }
//
// `frames` is the exact number of output frames wanted for that shot at the
// target fps (e.g. 3.24s @ 50fps = 162). Source clips are usually generated
// by LTX-2.5 at 25fps and 1920x1088; this script motion-interpolates each
// shot, scales/centre-crops to the delivery size, concatenates with hard
// cuts, and trims the final clip to total_frames. FFMPEG_PATH / FFPROBE_PATH
// env vars or ffmpeg/ffprobe keys in the spec can override binary discovery.

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_DIR = path.resolve(HERE, '..');
const WORKSPACE_DIR = path.resolve(PLUGIN_DIR, '..');

function fail(message) {
  console.error(`finalize-video: ${message}`);
  process.exit(1);
}

function findBinary(baseName) {
  const override = process.env[`${baseName.toUpperCase()}_PATH`];
  if (override) return override;
  const root = path.join(WORKSPACE_DIR, 'ffmpeg-tools');
  if (fs.existsSync(root)) {
    const stack = [root];
    while (stack.length) {
      const dir = stack.pop();
      let entries = [];
      try {
        entries = fs.readdirSync(dir, { withFileTypes: true });
      } catch {
        continue;
      }
      for (const entry of entries) {
        const full = path.join(dir, entry.name);
        if (entry.isDirectory()) stack.push(full);
        else if (entry.name.toLowerCase() === `${baseName}.exe`) return full;
      }
    }
  }
  return baseName;
}

function run(exe, args, label) {
  const result = spawnSync(exe, args, { stdio: 'inherit', windowsHide: true });
  if (result.error) fail(`${label} failed to start: ${result.error.message}`);
  if (result.status !== 0) fail(`${label} exited with code ${result.status}`);
}

function probe(ffprobe, input) {
  const result = spawnSync(
    ffprobe,
    ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height,avg_frame_rate,r_frame_rate,nb_frames,duration:format=duration', '-of', 'json', input],
    { encoding: 'utf8', windowsHide: true },
  );
  if (result.status !== 0) fail(`ffprobe error for ${input}: ${result.stderr}`);
  return JSON.parse(result.stdout);
}

const specPath = process.argv[2];
if (!specPath) fail('usage: finalize-video.mjs <spec.json>');
const spec = JSON.parse(fs.readFileSync(absPath(specPath), 'utf8'));
function absPath(value) {
  return path.isAbsolute(value) ? value : path.resolve(process.cwd(), value);
}

if (!Array.isArray(spec.shots) || spec.shots.length === 0) fail('spec.shots must be a non-empty array');
if (!spec.output) fail('spec.output is required');
const fps = Number(spec.fps ?? 50);
if (!Number.isInteger(fps) || fps < 1 || fps > 120) fail('spec.fps must be an integer 1..120');
const width = Number(spec.width ?? 1920);
const height = Number(spec.height ?? 1080);
if (!Number.isInteger(width) || !Number.isInteger(height) || width % 2 || height % 2) fail('spec.width/height must be even integers');
const shotFrames = spec.shots.map((shot) => {
  const frames = Number(shot.frames);
  if (!shot.input || !fs.existsSync(absPath(shot.input))) fail(`missing shot input: ${shot.input}`);
  if (!Number.isInteger(frames) || frames <= 0) fail(`invalid frames for ${shot.input}`);
  return frames;
});
const totalFrames = Number(spec.total_frames ?? shotFrames.reduce((a, b) => a + b, 0));
if (!Number.isInteger(totalFrames) || totalFrames <= 0 || totalFrames > shotFrames.reduce((a, b) => a + b, 0)) {
  fail('spec.total_frames must be a positive integer <= the sum of shot frames');
}
const output = absPath(spec.output);
const ffmpeg = spec.ffmpeg ? absPath(spec.ffmpeg) : findBinary('ffmpeg');
const ffprobe = spec.ffprobe ? absPath(spec.ffprobe) : findBinary('ffprobe');
const workParent = spec.work_dir ? absPath(spec.work_dir) : path.join(WORKSPACE_DIR, '_video_finalize_work');
fs.mkdirSync(workParent, { recursive: true });
const workDir = fs.mkdtempSync(path.join(workParent, 'run-'));

try {
  const intermediate = [];
  for (let i = 0; i < spec.shots.length; i++) {
    const shot = spec.shots[i];
    const targetFrames = shotFrames[i];
    const input = absPath(shot.input);
    const out = path.join(workDir, `shot-${String(i + 1).padStart(2, '0')}-${fps}fps.mp4`);
    const vf = [
      'tpad=stop_mode=clone:stop_duration=0.5',
      `minterpolate=fps=${fps}:mi_mode=mci:mc_mode=aobmc:me_mode=bidir:vsbmc=1`,
      `trim=end_frame=${targetFrames}`,
      'setpts=PTS-STARTPTS',
      `scale=${width}:${height}:force_original_aspect_ratio=increase`,
      `crop=${width}:${height}`,
    ].join(',');
    console.log(`[finalize] shot ${i + 1}/${spec.shots.length}: ${path.basename(input)} -> ${fps}fps, ${targetFrames} frames`);
    run(ffmpeg, ['-y', '-hide_banner', '-loglevel', 'error', '-i', input, '-vf', vf, '-an', '-c:v', 'libx264', '-preset', 'medium', '-crf', '15', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', out], `shot ${i + 1}`);
    const info = probe(ffprobe, out);
    const actual = Number(info.streams?.[0]?.nb_frames);
    if (actual !== targetFrames) fail(`shot ${i + 1} produced ${actual} frames, expected ${targetFrames}`);
    intermediate.push(out);
  }

  const tempFinal = path.join(workDir, 'final.mp4');
  const inputs = intermediate.flatMap((file) => ['-i', file]);
  const pads = intermediate.map((_, i) => `[${i}:v]`).join('');
  const filter = `${pads}concat=n=${intermediate.length}:v=1:a=0[v]`;
  console.log(`[finalize] concatenating ${intermediate.length} shots -> ${fps}fps / ${totalFrames} frames`);
  run(ffmpeg, ['-y', '-hide_banner', '-loglevel', 'error', ...inputs, '-filter_complex', filter, '-map', '[v]', '-an', '-frames:v', String(totalFrames), '-r', String(fps), '-c:v', 'libx264', '-preset', 'medium', '-crf', '16', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', tempFinal], 'final mux');
  fs.mkdirSync(path.dirname(output), { recursive: true });
  fs.copyFileSync(tempFinal, output);
  const info = probe(ffprobe, output);
  const stream = info.streams?.[0] ?? {};
  const actualFrames = Number(stream.nb_frames);
  const actualDuration = Number(info.format?.duration ?? stream.duration);
  if (actualFrames !== totalFrames) fail(`final file has ${actualFrames} frames, expected ${totalFrames}`);
  const stat = fs.statSync(output);
  const hash = crypto.createHash('sha256').update(fs.readFileSync(output)).digest('hex');
  console.log(JSON.stringify({
    output,
    width: stream.width,
    height: stream.height,
    fps: stream.avg_frame_rate,
    frames: actualFrames,
    duration_seconds: actualDuration,
    bytes: stat.size,
    sha256: hash,
  }, null, 2));
} finally {
  if (!spec.keep_work) {
    try { fs.rmSync(workDir, { recursive: true, force: true }); } catch { /* best effort */ }
  } else {
    console.log(`[finalize] work files kept in ${workDir}`);
  }
}
