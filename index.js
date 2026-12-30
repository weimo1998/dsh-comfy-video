import { readFileSync, existsSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { isTerminalStatus } from './lib/comfy-client.js';
import { MODEL_CATALOG, MODEL_PRIORITY } from './lib/model-catalog.js';
import { StudioService } from './lib/studio-service.js';
import { STUDIO_TEMPLATE_IDS } from './lib/studio-templates.js';
import { ProjectService } from './lib/project-service.js';
import { GpuLock } from './lib/gpu-lock.js';
import { registerPanelRoutes } from './lib/panel-api.js';
import { AppService, APP_DEFINITIONS } from './lib/app-service.js';
import { TtsService } from './lib/tts-service.js';
import { defaultGpuLockDir } from './lib/paths.js';

export const name = 'comfy-video';
export const inject = ['tools', 'skills', 'webServer'];

const SKILL_DESCRIPTION = '本地 AI 视频生产线（ComfyUI 全模态生成/增强/音乐 + 导演级流程 + 外部软件调用）。当用户想生成或编辑 AI 视频/AI 镜头/短片、图生视频、首尾帧、参考生视频、超分、插帧、配乐，或要制作一条完整视频时加载。';
const SKILL_TEXT = readFileSync(new URL('./skills/comfyui-video.md', import.meta.url), 'utf8');
const SKILL_PRODUCTION_TEXT = readFileSync(new URL('./skills/video-production.md', import.meta.url), 'utf8');
const PLUGIN_DIR = path.dirname(fileURLToPath(import.meta.url));

const PRESET_NAMES = Object.keys(MODEL_CATALOG.ltx25.presets);
const MODEL_CHOICES = ['auto', ...MODEL_PRIORITY];
const JSON_TEXT_OUTPUT = {
  schema: { type: 'object' },
  render: (_args, value) => [{ type: 'text', text: JSON.stringify(value, null, 2) }],
};

export function apply(ctx, config = {}) {
  const gpuLockDir = config && config.gpuLockDir
    ? String(config.gpuLockDir)
    : defaultGpuLockDir();
  const gpuLock = new GpuLock(gpuLockDir);
  const service = new StudioService(config, ctx.logger, gpuLock);
  const projects = new ProjectService({ projectsRoot: config?.projectsRoot, outputDir: service.cfg.outputDir }, ctx.logger);
  registerPanelRoutes(ctx, { service, projects, gpuLock });
  const apps = new AppService({
    pluginDir: PLUGIN_DIR, pythonExe: service.cfg.pythonExe, gpuLock, logger: ctx.logger, config,
  });
  const tts = new TtsService({
    pluginDir: PLUGIN_DIR,
    ttsPython: config?.ttsPython,
    asrPython: config?.asrPython,
    ttsModelRoot: config?.ttsModelRoot,
    asrModelRoot: config?.asrModelRoot,
    gpuLock,
    logger: ctx.logger,
  });

  ctx.tools.register({
    name: 'video_project',
    description:
      '视频生产线项目管理：创建标准项目目录（script/storyboard/keyframes/shots/enhanced/audio/3d/edit/final/review/logs/assets）、查看/更新阶段、记录审片门（storyboard / final_cut 的 pending/approved/rejected/skipped；skipped=用户明确跳过）、把成片复制交付到成片目录。status/list 还会读取 review/result_details.md 返回结果细节确认状态（制作前/交付前 已确认/已跳过）。' +
      '动作：create（需 name，可带 brief/aspect_ratio/resolution/fps/quality_tier）、list、status（带 id 返回项目与目录、最近文件）、update（id，可改 stage/notes/brief/quality_tier 或 format）、review（id+gate+status+notes）、deliver（id+source+output_name）。',
    parameters: {
      type: 'object',
      properties: {
        action: { type: 'string', enum: ['create', 'list', 'status', 'update', 'review', 'deliver'], description: '要执行的项目动作。' },
        id: { type: 'string', description: '项目 id（文件夹名，如 20261228_我的短片）。' },
        name: { type: 'string', description: 'create：项目名。' },
        brief: { type: 'string', description: '项目创意 brief / 备注。' },
        aspect_ratio: { type: 'string', description: '画幅，默认 16:9。' },
        resolution: { type: 'string', description: '分辨率，默认 1920x1080。' },
        fps: { type: 'number', description: '母版帧率，默认 25。' },
        quality_tier: { type: 'string', enum: ['draft', 'final'], description: '默认质量档（默认 final）。' },
        stage: { type: 'string', description: 'update：阶段名，如 planning / storyboard / generating / editing / final_review / delivered / storyboard_skipped / final_skipped。' },
        notes: { type: 'string', description: '备注（update/review 用）。' },
        gate: { type: 'string', enum: ['storyboard', 'final_cut'], description: 'review：审片门。' },
        status: { type: 'string', enum: ['pending', 'approved', 'rejected', 'skipped'], description: 'review：审片结果；skipped 表示用户明确跳过该审片门（如“直接出片/直接交付”），需在 notes 注明 skipped-by-user。' },
        source: { type: 'string', description: 'deliver：要交付的本地成片路径。' },
        output_name: { type: 'string', description: 'deliver：交付文件名（纯文件名，可省略）。' },
      },
      required: ['action'],
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 60000,
    async execute(args) {
      if (!args || typeof args.action !== 'string') throw new Error('action 必须是非空字符串');
      switch (args.action) {
        case 'create':
          return projects.create(args);
        case 'list':
          return projects.list();
        case 'status':
          return projects.status(args);
        case 'update': {
          if (!args.id) throw new Error('update 需要 id');
          const patch = {};
          for (const key of ['stage', 'notes', 'brief', 'quality_tier']) if (args[key] !== undefined) patch[key] = args[key];
          if (args.aspect_ratio !== undefined || args.resolution !== undefined || args.fps !== undefined) {
            patch.format = {};
            if (args.aspect_ratio !== undefined) patch.format.aspect_ratio = args.aspect_ratio;
            if (args.resolution !== undefined) patch.format.resolution = args.resolution;
            if (args.fps !== undefined) patch.format.fps = args.fps;
          }
          return projects.update({ id: args.id, ...patch });
        }
        case 'review': {
          if (!args.id) throw new Error('review 需要 id');
          return projects.review(args);
        }
        case 'deliver': {
          if (!args.id) throw new Error('deliver 需要 id');
          return projects.deliver(args);
        }
        default:
          throw new Error(`未知 action "${args.action}"`);
      }
    },
  });

  ctx.tools.register({
    name: 'comfy_video_generate',
    description:
      '用本地 ComfyUI 生成带音轨的视频；model 默认 auto，会自动选择效果最好的模型：minimax_h3（20步原版，画质最佳）→ fast_h3_v2（8步 NVFP4，画质接近原版、快约4倍）→ ltx25（4秒内短镜头/1080p/25fps 的快速方案）。' +
      '先把用户想法写成完整英文电影化提示词（主体、动作、镜头运动、光线、风格）；H3/FastH3 还能按提示词生成原生音频，可在末尾写 Audio: 环境声/对白/音效/配乐。' +
      'ComfyUI 没运行时自动启动。所选模型缺文件时会在后台自动下载并返回 status="model_downloading"（此时尚未提交视频任务）：反复调用 comfy_video_install_model 直到 status="ready"，再用同样的参数重新调用本工具提交。' +
      '正常提交后若返回 queued/running，就用 comfy_video_wait 等同一个 job_id，不要重复提交。完成后 output_path 是本次输出目录（默认 config.outputDir）里的 mp4。当前只支持文生视频；图生视频/首尾帧/参考生视频/超分/插帧/音乐等请用 comfy_video_workflow。',
    parameters: {
      type: 'object',
      properties: {
        prompt: {
          type: 'string',
          description: '视频提示词（强烈建议英文）。写清主体、动作、镜头运动（如 slow push-in）、光线、风格；越具体越好。用户说中文时由你先翻译成英文。H3/FastH3 可加 Audio: ... 描述环境声、对白、音效或配乐。',
        },
        model: {
          type: 'string',
          enum: MODEL_CHOICES,
          description: '默认 auto（=best）：按画质优先匹配 minimax_h3 → fast_h3_v2 → ltx25。auto 在 preset=draft、fps=25、约4秒内的短时长或超出 H3 分辨率/帧数限制时会自动改用 ltx25。想快可指定 fast_h3_v2；明确要最快/1080p 可指定 ltx25。',
        },
        preset: {
          type: 'string',
          enum: PRESET_NAMES,
          description: '画幅/时长档位：standard、portrait、draft、long、long_portrait、hd、hd_portrait。具体尺寸/帧数随模型不同：H3/FastH3 的 standard/portrait 是 960×544 / 544×960、124帧≈5.17秒，hd/hd_portrait 是 1344×768 / 768×1344，long 约10.13秒；LTX-2.5 的 standard/portrait 是 97帧≈4.04秒、draft 2.04秒、hd 是 1080p。初次只传 prompt 即可；与 duration_seconds 同时给时 preset 只决定画幅尺寸。',
        },
        duration_seconds: {
          type: 'number',
          description: '期望时长（秒，约 0.3–15.1）。自动吸附到合法帧网格：LTX 是 8k+1；H3/FastH3 是 17k+5（最短约5.17秒、最长约15.08秒）。auto 只在吸附结果与期望相差≤0.5秒时采用该模型，所以约4秒会选 ltx25，5秒以上优先 H3。与 frames 二选一。',
        },
        frames: {
          type: 'integer',
          description: '精确帧数（与 duration_seconds 二选一）：LTX 必须为 8k+1 且 9–241（97=4.04秒、241=10.04秒 @24fps）；MiniMax/FastH3 必须为 17k+5 且 124–362（124=5.17秒、362=15.08秒 @24fps）。',
        },
        fps: {
          type: 'integer',
          enum: [24, 25],
          description: '帧率，默认 24。H3/FastH3 只支持 24；auto 遇到 fps=25 会自动选 ltx25。',
        },
        width: {
          type: 'integer',
          description: '可选，覆盖 preset 的宽度；会向上取整到 32 的倍数。H3/FastH3 最大边 1344、总像素≤1,032,192；LTX 最大边 1920、总像素≤1920×1088。auto 超出 H3 上限时自动改用 ltx25。',
        },
        height: {
          type: 'integer',
          description: '可选，覆盖 preset 的高度；会向上取整到 32 的倍数。1080p 请用 1920×1088 或 1088×1920（并指定 model=ltx25）；H3/FastH3 最高 1344×768 或 768×1344。',
        },
        seed: {
          type: 'integer',
          description: '随机种子（0–2147483647）。省略则随机；带上返回的 seed 可复现同一镜头。',
        },
        negative_prompt: {
          type: 'string',
          description: '可选，仅 LTX-2.5 使用；H3/FastH3 没有负向输入，会忽略。默认使用内置的简短画质负面词。',
        },
        audio: {
          type: 'boolean',
          description: '是否保留音轨。H3/FastH3 默认 true（原生立体声；设 false 则不封装音频）；LTX 默认只在 97/241 帧时开启，其它帧数默认无声（可显式 true/false 覆盖）。',
        },
        wait_seconds: {
          type: 'number',
          description: '提交后本次调用最多等待多少秒（0–120，默认 30）。等待超时不会取消任务，继续调 comfy_video_wait 即可。',
        },
        output_name: {
          type: 'string',
          description: '可选，成片文件名（只能是文件名，不能带路径；可带或不带 .mp4）。省略则用任务编号命名，保存到 config.outputDir（默认 ~/Videos/DSH-Video-Studio）。',
        },
      },
      required: ['prompt'],
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 420000,
    async execute(args, exec) {
      return await service.generate(args, { signal: exec?.signal });
    },
  });

  ctx.tools.register({
    name: 'comfy_video_wait',
    description:
      '等待一个已经提交的视频任务完成（轮询 ComfyUI，不会重复提交）。返回 job_id、状态、模型、output_path、错误等。' +
      '如果仍是 queued/running，可以再次调用；任务完成或失败就停止等待。seconds 最大 300。',
    parameters: {
      type: 'object',
      properties: {
        job_id: { type: 'string', description: 'comfy_video_generate 返回的 job_id。' },
        seconds: { type: 'number', description: '本次最多等待秒数（1–300，默认 60）。超时不会取消任务。' },
      },
      required: ['job_id'],
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 360000,
    async execute(args, exec) {
      if (!args || typeof args.job_id !== 'string' || args.job_id.trim() === '') {
        throw new Error('job_id 必须是非空字符串');
      }
      return await service.waitForJob(args.job_id, args.seconds === undefined ? 60 : args.seconds, { signal: exec?.signal });
    },
  });

  ctx.tools.register({
    name: 'comfy_video_status',
    description:
      '查看本地 ComfyUI 视频环境：服务是否在运行、GPU 显存、队列、模型目录的安装状态、最近任务和输出目录。' +
      '传 job_id 时会刷新并返回该任务的状态；不传则返回总览。只查询，不会启动服务或提交任务。',
    parameters: {
      type: 'object',
      properties: {
        job_id: { type: 'string', description: '可选，只看并刷新这个任务。' },
      },
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 120000,
    async execute(args, exec) {
      const jobId = args?.job_id;
      if (jobId === undefined || jobId === null || jobId === '') {
        return await service.overview();
      }
      if (typeof jobId !== 'string') throw new Error('job_id 必须是字符串');
      service._requireJob(jobId);
      let refreshError = null;
      try {
        await service.refreshJob(jobId);
      } catch (error) {
        refreshError = error.message;
      }
      let health = { running: false, url: service.baseUrl, error: null };
      try {
        health = await service.serverHealth({ timeoutMs: 1500, signal: exec?.signal });
      } catch {
        // Keep a minimal server section.
      }
      if (!health.running && !isTerminalStatus(service._requireJob(jobId).status)) {
        service.markJobLost(jobId, 'ComfyUI 服务当前不可达，任务可能已随服务中断而丢失。请重新提交。');
        refreshError = refreshError || 'ComfyUI 服务不可达';
      }
      const job = service.viewJob(service._requireJob(jobId));
      return {
        job,
        server: { running: health.running, url: health.url, error: health.error ?? null },
        refresh_error: refreshError,
        ...(isTerminalStatus(job.status) ? {} : { hint: '任务还未结束。继续调用 comfy_video_wait 等待同一个 job_id，不要重复提交。' }),
      };
    },
  });

  ctx.tools.register({
    name: 'comfy_video_cancel',
    description: '取消排队中的本地 ComfyUI 视频任务，或中断正在运行的任务。只在用户明确想取消时使用。',
    parameters: {
      type: 'object',
      properties: {
        job_id: { type: 'string', description: '要取消的 job_id。' },
      },
      required: ['job_id'],
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 60000,
    async execute(args) {
      if (!args || typeof args.job_id !== 'string' || args.job_id.trim() === '') {
        throw new Error('job_id 必须是非空字符串');
      }
      return await service.cancelJob(args.job_id);
    },
  });

  ctx.tools.register({
    name: 'comfy_video_models',
    description:
      '查看可用的本地视频模型目录：画质排序、每个模型是否已安装、缺失文件、下载进度、每个 preset 的尺寸/帧数/时长，以及本机实测耗时。' +
      'auto 的画质顺序是 minimax_h3 → fast_h3_v2 → ltx25。生成前或要确认自动下载进度时调用本工具（只读，不启动下载）。',
    parameters: {
      type: 'object',
      properties: {},
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 60000,
    async execute() {
      return service.catalogView({ includePresets: true });
    },
  });

  ctx.tools.register({
    name: 'comfy_video_install_model',
    description:
      '下载/补全指定本地视频模型缺失的权重文件（通过 hf-mirror 和 hf-fetch 多线程后台下载，支持断点续传，无需用户手动操作）。' +
      'wait_seconds=0 表示只启动或查看后台下载；>0 时本轮最多等待这么多秒并在完成时返回 status="ready"。没完成就再次调用（同一 model），直到 ready；下载失败也可以再次调用继续。' +
      '如果模型已经安装则立即返回 ready。缺文件时 comfy_video_generate 会自动开始下载并返回该工具的用法。',
    parameters: {
      type: 'object',
      properties: {
        model: {
          type: 'string',
          enum: MODEL_PRIORITY,
          description: '模型 id：minimax_h3、fast_h3_v2 或 ltx25（ltx25 无自动下载地址，已安装）。',
        },
        wait_seconds: {
          type: 'number',
          description: '本次最多等待的秒数（0–300，默认 60）；0 只启动/查看。超时不会中断下载。',
        },
      },
      required: ['model'],
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 360000,
    async execute(args, exec) {
      if (!args || typeof args.model !== 'string' || args.model.trim() === '') {
        throw new Error('model 必须是非空字符串');
      }
      return await service.installModel(args.model, {
        waitSeconds: args.wait_seconds === undefined ? 60 : args.wait_seconds,
        signal: exec?.signal,
      });
    },
  });

  ctx.tools.register({
    name: 'comfy_video_workflow',
    description:
      '运行参数化的本地 ComfyUI 工作流模板：图生视频（h3_i2v / hyperflow_i2v / wan22_5b_i2v）、首尾帧（h3_flf / hyperflow_flf）、参考生视频（h3_ref2v / hyperflow_r2v / fasth3_r2v）、快速文生视频（hyperflow_t2v）、Hunyuan 文生视频（hunyuan15_t2v）、VACE 视频重演（vace_v2v）、ACE-Step 音乐（ace_step_music）、文生图/关键帧（ideogram_t2i）、3D 建模（hunyuan3d_2_1 白模 / pixal3d PBR / trellis2 PBR / triposplat 高斯+网格 / direct3d_v3 网格精修，输出 GLB/SPZ）、SeedVR2 超分（seedvr2_upscale，终稿推荐）、RIFE 插帧（rife_interpolate）、RelayVSR 超分（relayvsr_upscale，⚠️ 仅快速预览，输出发灰/低对比，禁用于终稿）、音频驱动口型（wan22_s2v / wan22_s2v_long / infinitetalk）。' +
      '先调用 comfy_video_templates 查看每个模板的素材/参数与约束。图片/视频/音频输入传本地绝对路径，会自动上传到 ComfyUI input。模板产物返回 job_id；若 status=queued/running，用 comfy_video_wait 等同一个 job_id（不要重复提交）。默认输出到成片目录，也可用 output_dir 指定项目子目录。',
    parameters: {
      type: 'object',
      properties: {
        template: { type: 'string', enum: STUDIO_TEMPLATE_IDS, description: '工作流模板 id，先 comfy_video_templates 查询。' },
        prompt: { type: 'string', description: '提示词（英文更稳；参考图模板用 <Picture 1> 等标签）。音乐模板里作为 tags（风格/流派描述）。enhance 与 3D 模板不需要。' },
        negative_prompt: { type: 'string', description: '负向提示词（仅支持该输入的模板：hunyuan15_t2v、wan22_5b_i2v、vace_v2v）。' },
        first_frame: { type: 'string', description: '第一帧图片本地路径（i2v / flf 模板）。' },
        last_frame: { type: 'string', description: '最后一帧图片本地路径（flf 模板）。' },
        reference_images: { type: 'array', items: { type: 'string' }, description: '参考图本地路径数组（h3_ref2v 1–9 张；hyperflow_r2v 1–2 张；fasth3_r2v 1–9 张）。' },
        image: { type: 'string', description: '3D 模板（hunyuan3d_2_1 / pixal3d / trellis2 / triposplat）的单张输入图片本地路径。' },
        mesh: { type: 'string', description: 'direct3d_v3 的输入粗网格本地路径（.glb / .gltf / .obj / .stl）。' },
        front_image: { type: 'string', description: 'direct3d_v3 的正面参考图本地路径（与粗网格朝向对齐）。' },
        control_video: { type: 'string', description: 'VACE v2v 的驱动/被重绘视频本地路径。' },
        reference_image: { type: 'string', description: 'VACE v2v 参考图（可选）；wan22_s2v / wan22_s2v_long / infinitetalk 的参考人物图（必填，本地路径）。' },
        video: { type: 'string', description: 'enhance 模板（SeedVR2 / RIFE / RelayVSR）的输入视频本地路径。' },
        input_audio: { type: 'string', description: '音频驱动模板（wan22_s2v / wan22_s2v_long / infinitetalk）的语音/歌曲音频本地路径（.wav；时长应匹配目标帧数÷fps）。' },
        width: { type: 'integer', description: '输出宽度；H3/HyperFlow 系默认 960，会向上取整到 32 的倍数，上限 1344。' },
        height: { type: 'integer', description: '输出高度；H3/HyperFlow 系默认 544，会向上取整到 32 的倍数，上限 1344。' },
        frames: { type: 'integer', description: '精确帧数（与 duration_seconds 二选一）。H3/HyperFlow：17k+5，124–362；Hunyuan/Wan：4k+1。' },
        duration_seconds: { type: 'number', description: '期望时长（秒）。H3/HyperFlow 自动吸附 17k+5 帧数并校验误差 ≤0.5 秒；音乐模板表示时长（5–240 秒）。' },
        fps: { type: 'integer', description: '帧率。H3/HyperFlow/FastH3 只支持 24；hunyuan/wan 默认 24；vace 默认 16；rife 需填目标帧率（默认 48）。' },
        seed: { type: 'integer', description: '随机种子 0–2147483647，省略随机。' },
        steps: { type: 'integer', description: '推理步数（模板有默认值；H3 原版 20；HyperFlow 8 可选 4/6/8；Hunyuan3D 2.1 默认 30；TripoSplat 默认 20；Direct3D-V3 固定 15×3 阶段）。' },
        latent_resolution: { type: 'integer', description: 'hunyuan3d_2_1 的 latent 分辨率（默认 4096，2048–8192）。' },
        octree_resolution: { type: 'integer', description: 'hunyuan3d_2_1 的 octree 解码分辨率（默认 256，128–512）。' },
        threshold: { type: 'number', description: 'hunyuan3d_2_1 的 voxel→mesh 阈值（默认 0.6，0–1）。' },
        algorithm: { type: 'string', enum: ['surface net', 'basic'], description: 'hunyuan3d_2_1 的 voxel→mesh 算法（默认 surface net）。' },
        num_gaussians: { type: 'integer', description: 'triposplat 的高斯数量（默认 262144，16384–1048576，32 的倍数）。' },
        export_mesh: { type: 'boolean', description: 'triposplat 是否同时导出网格 GLB（默认 true；false 只输出 SPZ）。' },
        audio: { type: 'boolean', description: '是否保留原生音轨（H3/HyperFlow/FastH3 默认 true；enable 模板用 keep_audio）。' },
        cfg: { type: 'number', description: 'CFG（wan22_5b_i2v 默认 5；vace_v2v 默认 1；音乐默认 1）。' },
        strength: { type: 'number', description: 'VACE v2v 控制强度（默认 1）。' },
        ref_image_size: { type: 'string', enum: ['match', 'max'], description: '参考图尺寸策略（h3_ref2v / fasth3_r2v 使用；默认 match；max 更贵但保真）。' },
        lyrics: { type: 'string', description: '音乐模板歌词（可选）。' },
        bpm: { type: 'integer', description: '音乐模板 BPM（可选）。' },
        language: { type: 'string', description: '音乐模板语言（可选，如 zh / en）。' },
        keyscale: { type: 'string', description: '音乐模板调式（可选，如 E minor）。' },
        timesignature: { type: 'integer', description: '音乐模板拍号（可选，默认 4）。' },
        cfg_scale: { type: 'number', description: '音乐文本编码器 CFG（可选）。' },
        format: { type: 'string', enum: ['flac', 'mp3', 'opus'], description: '音乐输出格式（默认 flac）。' },
        magic_prompt: { type: 'boolean', description: 'ideogram_t2i：是否用 LLM 扩写提示词（默认 true）。' },
        multiplier: { type: 'number', description: 'SeedVR2 放大倍率（默认 2，0–4）；RIFE 插帧倍率（2–4 整数，默认 2）。' },
        overlap: { type: 'integer', description: 'SeedVR2 时序重叠（默认 4，0–32）。' },
        color: { type: 'string', description: 'SeedVR2 颜色校正（默认 lab）。' },
        seedvr_model: { type: 'string', enum: ['3b', '7b'], description: 'SeedVR2 模型档（3b 快、7b 质量优先；需已安装）。' },
        rife_model: { type: 'string', description: 'RIFE 模型文件名（默认 rife_v4.26_heavy.safetensors）。' },
        detail: { type: 'number', description: 'RelayVSR 细节强度（默认 1.0）。' },
        keep_audio: { type: 'boolean', description: '增强类模板是否保留输入音轨（默认 true）。' },
        output_name: { type: 'string', description: '输出文件名（纯文件名，可省略）。' },
        output_dir: { type: 'string', description: '可选输出目录（默认 config.outputDir；项目中间产物建议指向项目目录）。' },
        wait_seconds: { type: 'number', description: '提交后本次最多等待秒数（0–120，默认 30）。超时用 comfy_video_wait 继续等待同一 job_id。' },
      },
      required: ['template'],
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 420000,
    async execute(args, exec) {
      if (!args || typeof args.template !== 'string' || args.template.trim() === '') throw new Error('template 必须是非空字符串');
      return await service.runWorkflow(args.template, args, { signal: exec?.signal });
    },
  });

  ctx.tools.register({
    name: 'comfy_video_templates',
    description:
      '列出 comfy_video_workflow 可用的全部工作流模板：id、标题、说明、素材要求、默认步数、帧数/分辨率/帧率约束与默认参数。只读，生成前先查它。',
    parameters: { type: 'object', properties: {}, additionalProperties: false },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 30000,
    async execute() {
      return service.studioCatalog();
    },
  });

  for (const def of Object.values(APP_DEFINITIONS)) {
    ctx.tools.register({
      name: def.tool,
      description:
        `${def.title} 自动化入口。${def.description} ` +
        `params 可用键：${def.paramsHint}。重任务自动走全局 GPU 串行锁；首次使用某软件前先调用 action="probe" 确认可用与路径，再执行具体动作。` +
        `详细使用说明见插件 README 的「外部软件适配器」章节。`,
      parameters: {
        type: 'object',
        properties: {
          action: { type: 'string', enum: def.actions, description: '动作名（见工具描述）。' },
          params: { type: 'object', description: `动作参数键值对（键名见工具描述）：${def.paramsHint}`, additionalProperties: true },
        },
        required: ['action'],
        additionalProperties: false,
      },
      output: JSON_TEXT_OUTPUT,
      timeoutMs: 1800000,
      async execute(args) {
        if (!args || typeof args.action !== 'string' || args.action.trim() === '') throw new Error('action 必须是非空字符串');
        return await apps.run(def.id, args.action.trim(), args.params || {});
      },
    });
  }

  ctx.tools.register({
    name: 'video_tts',
    description:
      '配音/旁白合成。engine 默认 voxcpm（本地 VoxCPM2，音色设计+克隆，48kHz）；dots（本地 dots.tts-soar，关键句 A/B）；edge（在线 Edge TTS，个人学习草稿/兜底）。' +
      '逐句生成便于对口型与剪辑。可用 speaker_desc（音色描述）或 ref_audio+ref_text（参考音克隆）区分角色；instruct 可写语气/语速指令。输出 wav/mp3 到指定绝对路径（目录自动创建）。GPU 锁自动排队。',
    parameters: {
      type: 'object',
      properties: {
        text: { type: 'string', description: '要合成的文本（中文/英文）。' },
        output: { type: 'string', description: '输出文件绝对路径（.wav 推荐，或 .mp3）。' },
        engine: { type: 'string', enum: ['voxcpm', 'dots', 'edge'], description: 'TTS 引擎，默认 voxcpm。' },
        language: { type: 'string', description: '语言（默认 Chinese）。' },
        speaker_desc: { type: 'string', description: '音色/角色描述（VoxCPM2 音色设计；如“中年男声，低沉，讲故事的语速”）。' },
        ref_audio: { type: 'string', description: '参考音文件绝对路径（克隆音色；VoxCPM2/dots）。' },
        ref_text: { type: 'string', description: '参考音对应文本。' },
        instruct: { type: 'string', description: '风格/情绪/语速指令（可选）。' },
        rate: { type: 'string', description: '语速（edge 可传如 +10%）。' },
        voice: { type: 'string', description: 'Edge 音色名（如 zh-CN-YunxiNeural）。' },
        seed: { type: 'integer', description: '随机种子（可选）。' },
        timeout_seconds: { type: 'number', description: '超时秒数（默认 1200 秒内）。' },
      },
      required: ['text', 'output'],
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 1500000,
    async execute(args) {
      if (!args || typeof args.text !== 'string' || !args.text.trim()) throw new Error('text 不能为空');
      if (typeof args.output !== 'string' || !args.output.trim()) throw new Error('output 必须是输出文件路径');
      return await tts.synth(args);
    },
  });

  ctx.tools.register({
    name: 'video_asr',
    description:
      '本地语音识别/字幕：Qwen3-ASR-1.7B + Qwen3-ForcedAligner-0.6B（中文强、时间戳准）。action=transcribe 输出 JSON；action=subtitles 输出 SRT。' +
      '提供 script（剧本文本或文件路径）时只做强制对齐不重新识别；不提供则识别。输入为音频或视频本地路径。GPU 锁自动排队。',
    parameters: {
      type: 'object',
      properties: {
        action: { type: 'string', enum: ['transcribe', 'subtitles'], description: 'transcribe→JSON；subtitles→SRT（默认）。' },
        input: { type: 'string', description: '输入音频/视频文件绝对路径。' },
        output: { type: 'string', description: '输出文件绝对路径（.json 或 .srt）。' },
        script: { type: 'string', description: '可选：已知剧本文本或文件路径（提供时只对齐）。' },
        language: { type: 'string', description: '语言（默认 Chinese）。' },
        timeout_seconds: { type: 'number', description: '超时秒数（可选）。' },
      },
      required: ['input', 'output'],
      additionalProperties: false,
    },
    output: JSON_TEXT_OUTPUT,
    timeoutMs: 1500000,
    async execute(args) {
      if (!args || typeof args.input !== 'string' || !args.input.trim()) throw new Error('input 必须是音频/视频文件路径');
      if (typeof args.output !== 'string' || !args.output.trim()) throw new Error('output 必须是输出文件路径');
      return await tts.asr(args);
    },
  });

  ctx.skills.register({
    name: 'comfyui-video',
    description: SKILL_DESCRIPTION,
    content: SKILL_TEXT,
    source: 'local-plugin',
    invocation: { modelInvocable: true, userInvocable: true },
  });

  ctx.skills.register({
    name: 'video-production',
    description: '本地 AI 视频生产线导演级总控：需求→自动 /grilling 结果细节确认（制作前 + 交付前）→分镜/关键帧→ComfyUI 生成/增强→TTS/字幕→PR/AE/PS/剪映/Blender/C4D/UE→审片→交付。用户要做完整视频、短片、成片或多镜头片子时加载。',
    content: SKILL_PRODUCTION_TEXT,
    source: 'local-plugin',
    invocation: { modelInvocable: true, userInvocable: true },
  });
}
