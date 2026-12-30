// Direct smoke test for the ComfyUI video service (does not go through the model).
//
//   node test/smoke.mjs overview
//   node test/smoke.mjs generate --preset standard --prompt "..." [--model auto|minimax_h3|fast_h3_v2|ltx25]
//        [--frames 97] [--fps 24] [--width 960 --height 544] [--seed 123] [--audio true] [--duration 4] [--name test-name]
//   node test/smoke.mjs wait <job_id> [seconds]
//   node test/smoke.mjs cancel <job_id>
//
// On this Desktop install, run it with:
//   $env:ELECTRON_RUN_AS_NODE='1'
//   & $env:DSH_NODE_EXECUTABLE test/smoke.mjs overview

import { ComfyVideoService, isTerminalStatus } from '../lib/comfy-client.js';

const argv = process.argv.slice(2);
const command = argv.shift() || 'overview';
const positional = [];
const flags = {};
for (let i = 0; i < argv.length; i++) {
  const token = argv[i];
  if (token.startsWith('--')) {
    const key = token.slice(2);
    const next = argv[i + 1];
    if (next === undefined || next.startsWith('--')) flags[key] = true;
    else {
      flags[key] = next;
      i += 1;
    }
  } else positional.push(token);
}

const logger = {
  info: (...parts) => console.error(...parts),
  warn: (...parts) => console.error(...parts),
};
const service = new ComfyVideoService({}, logger);
const print = (value) => console.log(JSON.stringify(value, null, 2));

if (command === 'overview') {
  print(await service.overview());
} else if (command === 'generate') {
  const input = {
    prompt: flags.prompt || positional.join(' ') || 'A cinematic slow push-in shot of rain falling on a neon-lit city street at night, vibrant reflections on wet asphalt, shallow depth of field, photorealistic.',
    preset: flags.preset || 'standard',
  };
  for (const key of ['duration_seconds', 'frames', 'fps', 'width', 'height', 'seed', 'wait_seconds']) {
    if (flags[key] !== undefined) input[key] = Number(flags[key]);
  }
  if (flags.duration !== undefined) input.duration_seconds = Number(flags.duration);
  const flagMap = { negative_prompt: 'negative_prompt', name: 'output_name', output_name: 'output_name' };
  for (const [flag, key] of Object.entries(flagMap)) {
    if (flags[flag] !== undefined) input[key] = String(flags[flag]);
  }
  if (flags.audio !== undefined) input.audio = String(flags.audio).toLowerCase() === 'true';
  if (flags.model !== undefined) input.model = String(flags.model);
  input.wait_seconds = flags.wait_seconds !== undefined ? Number(flags.wait_seconds) : 30;
  let view = await service.generate(input, {});
  print(view);
  if (view.status === 'model_downloading' || view.status === 'model_download_failed') {
    let state = await service.installModel(view.model, { waitSeconds: 60 });
    print(state);
    while (state.status === 'downloading') {
      state = await service.installModel(view.model, { waitSeconds: 60 });
      print(state);
    }
    if (state.status !== 'ready') {
      console.error('Model download did not reach ready:', state.status);
      process.exit(1);
    }
    view = await service.generate(input, {});
    print(view);
  }
  while (!isTerminalStatus(view.status)) {
    view = await service.waitForJob(view.job_id, flags.poll === undefined ? 240 : Number(flags.poll), {});
    print(view);
  }
  if (view.status !== 'completed') process.exitCode = 1;
} else if (command === 'wait') {
  const jobId = positional[0];
  if (!jobId) throw new Error('usage: smoke.mjs wait <job_id> [seconds]');
  const view = await service.waitForJob(jobId, positional[1] === undefined ? 240 : Number(positional[1]), {});
  print(view);
  if (view.status !== 'completed') process.exitCode = 1;
} else if (command === 'cancel') {
  const jobId = positional[0];
  if (!jobId) throw new Error('usage: smoke.mjs cancel <job_id>');
  print(await service.cancelJob(jobId));
} else {
  throw new Error(`unknown command: ${command}`);
}
