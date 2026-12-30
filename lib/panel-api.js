// Host-side JSON/file API backing the DSH client panel (same-origin fetch).
// Registered on ctx.webServer under /video-production/api with required auth.

import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';

const API_PREFIX = '/video-production/api';
const MEDIA_EXT = new Set(['.mp4', '.mov', '.webm', '.mkv', '.jpg', '.jpeg', '.png', '.webp', '.flac', '.mp3', '.wav', '.srt']);

function sendJson(res, status, payload) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  res.statusCode = status;
  res.setHeader('content-type', 'application/json; charset=utf-8');
  res.setHeader('cache-control', 'no-store');
  res.setHeader('content-length', body.length);
  res.end(body);
}

function readBody(req, limit = 1024 * 1024) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > limit) {
        reject(new Error('请求体过大'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      try {
        const text = Buffer.concat(chunks).toString('utf8');
        resolve(text ? JSON.parse(text) : {});
      } catch (error) {
        reject(new Error(`JSON 解析失败：${error.message}`));
      }
    });
    req.on('error', reject);
  });
}

function contentType(file) {
  const ext = path.extname(file).toLowerCase();
  return {
    '.mp4': 'video/mp4', '.mov': 'video/quicktime', '.webm': 'video/webm', '.mkv': 'video/x-matroska',
    '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png', '.webp': 'image/webp',
    '.flac': 'audio/flac', '.mp3': 'audio/mpeg', '.wav': 'audio/wav', '.srt': 'text/plain; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
  }[ext] || 'application/octet-stream';
}

function insideDir(file, dir) {
  const rel = path.relative(path.resolve(dir), path.resolve(file));
  return rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel));
}

function listFiles(dir, max = 12) {
  try {
    return fs.readdirSync(dir, { withFileTypes: true })
      .filter((entry) => entry.isFile())
      .map((entry) => {
        const full = path.join(dir, entry.name);
        try {
          const stat = fs.statSync(full);
          return { name: entry.name, path: full, bytes: stat.size, modifiedAt: stat.mtime.toISOString() };
        } catch { return null; }
      })
      .filter(Boolean)
      .filter((f) => MEDIA_EXT.has(path.extname(f.name).toLowerCase()))
      .sort((a, b) => b.modifiedAt.localeCompare(a.modifiedAt))
      .slice(0, max);
  } catch { return []; }
}

function defaultResolution(aspect) {
  if (aspect === '9:16') return '1080x1920';
  if (aspect === '1:1') return '1080x1080';
  if (aspect === '4:3') return '1440x1080';
  return '1920x1080';
}

export function registerPanelRoutes(ctx, { service, projects, gpuLock }) {
  if (!ctx.webServer || typeof ctx.webServer.register !== 'function') {
    ctx.logger?.warn ? ctx.logger.warn('[comfy-video] webServer 不可用，跳过面板 API 注册') : null;
    return null;
  }

  const buildState = async () => {
    let overview = null;
    try { overview = await service.overview(); } catch (error) { overview = { server: { running: false, error: error.message }, recent_jobs: [] }; }
    let projectList = [];
    try { projectList = projects.list().projects; } catch { projectList = []; }
    let gpu = { held: false, owner: null };
    try { gpu = gpuLock.status(); } catch { /* ignore */ }
    return {
      ts: Date.now(),
      server: overview.server,
      gpu_lock: { held: Boolean(gpu.held), label: gpu.owner?.label ?? null, acquired_at: gpu.owner?.acquiredAt ?? null },
      jobs: overview.recent_jobs ?? [],
      projects: projectList,
      outputs: listFiles(service.cfg.outputDir, 12),
      output_dir: service.cfg.outputDir,
      projects_root: projects.root,
      default_fps: 25,
    };
  };

  const handle = async (req, res) => {
    const url = new URL(req.url ?? '/', 'http://localhost');
    const sub = url.pathname.slice(API_PREFIX.length) || '/';
    try {
      if (req.method === 'GET' && sub === '/state') {
        return sendJson(res, 200, await buildState());
      }
      if (req.method === 'GET' && sub === '/file') {
        const file = url.searchParams.get('path');
        if (!file) return sendJson(res, 400, { error: '缺少 path' });
        const abs = path.resolve(file);
        if (!insideDir(abs, projects.root) && !insideDir(abs, service.cfg.outputDir)) {
          return sendJson(res, 403, { error: '只能读取项目目录或成片目录内的文件' });
        }
        let stat;
        try { stat = fs.statSync(abs); } catch { return sendJson(res, 404, { error: '文件不存在' }); }
        if (!stat.isFile()) return sendJson(res, 400, { error: '不是文件' });
        res.setHeader('content-type', contentType(abs));
        res.setHeader('accept-ranges', 'bytes');
        const range = req.headers.range;
        if (range && /^bytes=\d*-\d*$/.test(range)) {
          const [startStr, endStr] = range.replace('bytes=', '').split('-');
          let start = startStr === '' ? Math.max(0, stat.size - Number(endStr || 0)) : Number(startStr);
          let end = endStr === '' ? stat.size - 1 : Math.min(Number(endStr), stat.size - 1);
          if (!Number.isFinite(start) || !Number.isFinite(end) || start > end || start >= stat.size) {
            res.statusCode = 416;
            res.setHeader('content-range', `bytes */${stat.size}`);
            res.end();
            return;
          }
          res.statusCode = 206;
          res.setHeader('content-range', `bytes ${start}-${end}/${stat.size}`);
          res.setHeader('content-length', end - start + 1);
          fs.createReadStream(abs, { start, end }).pipe(res);
          return;
        }
        res.statusCode = 200;
        res.setHeader('content-length', stat.size);
        fs.createReadStream(abs).pipe(res);
        return;
      }
      if (req.method === 'POST' && sub === '/action') {
        const body = await readBody(req);
        if (!body || typeof body !== 'object') return sendJson(res, 400, { ok: false, error: '请求体必须是 JSON 对象' });
        if (body.action === 'begin') {
          const aspect = String(body.aspect_ratio ?? '16:9');
          const created = projects.create({
            name: body.name || `项目-${new Date().toISOString().slice(0, 16).replace('T', '-')}`,
            brief: body.brief ?? '',
            aspect_ratio: aspect,
            resolution: body.resolution || defaultResolution(aspect),
            fps: body.fps ?? 25,
            quality_tier: body.quality_tier ?? 'final',
          });
          const p = created.project;
          const durationNote = body.duration_seconds ? `，期望时长约 ${body.duration_seconds} 秒` : '';
          const agentPrompt = [
            '请用视频生产线制作这个项目（先加载 video-production 与 comfyui-video 技能；按 video-production 的「自动 /grilling 结果细节确认」执行）：',
            `项目 id：${p.id}`,
            `用户 brief：${p.brief || '（见项目）'}`,
            `已设定规格：画幅 ${p.format.aspect_ratio}，母版分辨率 ${p.format.resolution}，${p.format.fps}fps，质量档 ${p.quality_tier}${durationNote}。`,
            '开始前自动加载 grilling 技能，按「设计树 + 轮次 + 每题推荐答案」格式确认成片结果细节（交付物与规格、时长/镜头/剧情、角色/风格参考、声音/字幕、3D/包装、质量档与限制）；把回答写入 <project>/review/result_details.md，未确认前不要进入分镜/生成（用户明确说“不用确认/直接出片/按默认”时记录 skipped-by-user）。',
            '用 video_project action=status id 查看项目；按 video-production 流程推进：分镜/关键帧审片点 → 生成镜头/音频/3D/合成 → 终剪审片 → 交付前再次自动用 grilling 技能确认实际结果细节（ffprobe/抽帧/响度/字幕/文件清单）→ 母版导出 → video_project action=deliver。',
            '审片节点把审片包文件路径发给用户；用户说“直接出片/直接交付”时用 video_project action=review status=skipped（notes 写 skipped-by-user）记录被跳过的 storyboard/final_cut 审片门，不要留在 pending；交付前的结果细节 grilling 仍需执行（除非用户明确说“不用确认，直接交付”）并写入 review/result_details.md。每个阶段结束时用 video_project action=update 更新 stage。',
          ].join('\n');
          return sendJson(res, 200, { ok: true, project_id: p.id, project_dir: created.project_dir, agent_prompt: agentPrompt });
        }
        if (body.action === 'cancel') {
          if (!body.job_id) return sendJson(res, 400, { ok: false, error: '缺少 job_id' });
          const result = await service.cancelJob(String(body.job_id));
          return sendJson(res, 200, { ok: true, result });
        }
        if (body.action === 'review') {
          if (!body.project_id) return sendJson(res, 400, { ok: false, error: '缺少 project_id' });
          const result = projects.review({
            id: String(body.project_id), gate: String(body.gate ?? ''), status: String(body.status ?? ''), notes: String(body.notes ?? ''),
          });
          return sendJson(res, 200, { ok: true, result });
        }
        if (body.action === 'open_folder') {
          let dir;
          if (body.project_id) {
            const status = projects.status({ id: String(body.project_id) });
            dir = status.project_dir;
          } else dir = service.cfg.outputDir;
          if (!dir || !fs.existsSync(dir)) return sendJson(res, 404, { ok: false, error: '目录不存在' });
          const child = spawn('explorer.exe', [dir], { detached: true, windowsHide: true, stdio: 'ignore' });
          child.unref();
          return sendJson(res, 200, { ok: true, opened: dir });
        }
        return sendJson(res, 400, { ok: false, error: `未知 action：${body.action}` });
      }
      return sendJson(res, 404, { error: 'not found' });
    } catch (error) {
      return sendJson(res, 500, { ok: false, error: String(error?.message ?? error) });
    }
  };

  try {
    const disposer = ctx.webServer.register({ kind: 'prefix', path: API_PREFIX, auth: 'required', handler: handle });
    ctx.logger?.info ? ctx.logger.info('[comfy-video] 面板 API 已注册：/video-production/api') : null;
    return disposer;
  } catch (error) {
    ctx.logger?.warn ? ctx.logger.warn(`[comfy-video] 面板 API 注册失败：${error.message}`) : null;
    return null;
  }
}
