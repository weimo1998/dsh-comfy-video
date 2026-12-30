// Project management for the local video production line: standard directory
// layout, review gates and delivery records. Keeps state in project.json.

import fs from 'node:fs';
import path from 'node:path';
import { defaultProjectsRoot, defaultOutputDir } from './paths.js';

export const DEFAULT_PROJECTS_ROOT = defaultProjectsRoot();
export const STANDARD_DIRS = ['script', 'storyboard', 'keyframes', 'shots', 'enhanced', 'audio', '3d', 'edit', 'final', 'review', 'logs', 'assets'];
const RENDERABLE = ['shots', 'enhanced', 'audio', '3d', 'edit', 'final', 'keyframes', 'storyboard'];

function nowIso() { return new Date().toISOString(); }

function sanitizeName(name) {
  const trimmed = String(name ?? '').trim();
  if (!trimmed) throw new Error('项目 name 不能为空');
  if (trimmed.length > 60) throw new Error('项目 name 过长（最多 60 字符）');
  const cleaned = trimmed.replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_').replace(/[. ]+$/g, '');
  if (!cleaned) throw new Error('项目 name 无效');
  return cleaned;
}

function uniqueList(dir, max = 20) {
  try {
    return fs.readdirSync(dir, { withFileTypes: true })
      .filter((e) => e.isFile())
      .map((e) => ({ name: e.name, bytes: fs.statSync(path.join(dir, e.name)).size, modifiedAt: fs.statSync(path.join(dir, e.name)).mtime.toISOString() }))
      .sort((a, b) => b.modifiedAt.localeCompare(a.modifiedAt))
      .slice(0, max);
  } catch {
    return [];
  }
}

// Reads review/result_details.md (written by the automatic /grilling flow) and
// reports whether the pre-production and pre-delivery confirmations were done,
// skipped by the user, or not recorded yet. Used by the panel badges.
function readResultDetails(dir) {
  const file = path.join(dir, 'review', 'result_details.md');
  try {
    if (!fs.existsSync(file)) return { exists: false };
    const text = fs.readFileSync(file, 'utf8');
    const preSkipped = /制作前[^\n]{0,80}skipped-by-user/i.test(text);
    const finalSkipped = /交付前[^\n]{0,80}skipped-by-user/i.test(text);
    const preConfirmed = !preSkipped && /制作前[^\n]{0,80}(已确认|确认通过|用户确认)/.test(text);
    const finalConfirmed = !finalSkipped && /交付前[^\n]{0,80}(已确认|确认通过|用户确认)/.test(text);
    return {
      exists: true,
      updatedAt: fs.statSync(file).mtime.toISOString(),
      preConfirmed,
      preSkipped,
      finalConfirmed,
      finalSkipped,
    };
  } catch {
    return { exists: false };
  }
}

export class ProjectService {
  constructor(config = {}, logger = null) {
    this.root = path.resolve(String(config.projectsRoot || DEFAULT_PROJECTS_ROOT));
    this.outputDir = path.resolve(String(config.outputDir || defaultOutputDir()));
    this.logger = logger;
  }

  log(level, message) {
    try {
      const fn = this.logger && typeof this.logger[level] === 'function' ? this.logger[level].bind(this.logger) : null;
      if (fn) fn(`[video-project] ${message}`);
    } catch { /* ignore */ }
  }

  _projectDir(id) {
    const clean = String(id ?? '').trim();
    if (!clean || clean !== path.basename(clean) || clean.includes('..') || /[\\/:*?"<>|]/.test(clean)) {
      throw new Error(`无效的项目 id："${id}"`);
    }
    const dir = path.join(this.root, clean);
    if (!fs.existsSync(path.join(dir, 'project.json'))) throw new Error(`找不到项目 "${clean}"（${dir}）`);
    return dir;
  }

  _read(id) {
    const dir = this._projectDir(id);
    return { dir, project: JSON.parse(fs.readFileSync(path.join(dir, 'project.json'), 'utf8')) };
  }

  _write(dir, project) {
    project.updatedAt = nowIso();
    const temp = path.join(dir, 'project.json.tmp');
    fs.writeFileSync(temp, JSON.stringify(project, null, 2), 'utf8');
    fs.renameSync(temp, path.join(dir, 'project.json'));
  }

  create(args) {
    const name = sanitizeName(args.name);
    const date = new Date();
    const pad = (n) => String(n).padStart(2, '0');
    const stamp = `${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())}`;
    let id = `${stamp}_${name}`;
    fs.mkdirSync(this.root, { recursive: true });
    let suffix = 2;
    while (fs.existsSync(path.join(this.root, id))) id = `${stamp}_${name}_${suffix++}`;
    const dir = path.join(this.root, id);
    fs.mkdirSync(dir);
    for (const sub of STANDARD_DIRS) fs.mkdirSync(path.join(dir, sub), { recursive: true });
    const project = {
      version: 1,
      id,
      name,
      createdAt: nowIso(),
      updatedAt: nowIso(),
      stage: 'planning',
      brief: String(args.brief ?? ''),
      format: {
        aspect_ratio: String(args.aspect_ratio ?? '16:9'),
        resolution: String(args.resolution ?? '1920x1080'),
        fps: Number(args.fps ?? 25),
      },
      quality_tier: String(args.quality_tier ?? 'final'),
      review: {
        storyboard: { status: 'pending', updatedAt: null, notes: '' },
        final_cut: { status: 'pending', updatedAt: null, notes: '' },
      },
      deliveries: [],
      notes: String(args.notes ?? ''),
    };
    this._write(dir, project);
    this.log('info', `创建项目 ${id}（${dir}）`);
    return { ok: true, project, project_dir: dir, subdirs: STANDARD_DIRS };
  }

  list() {
    let entries = [];
    try { entries = fs.readdirSync(this.root, { withFileTypes: true }); } catch { entries = []; }
    const projects = [];
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      const dir = path.join(this.root, entry.name);
      const file = path.join(dir, 'project.json');
      if (!fs.existsSync(file)) continue;
      try {
        const p = JSON.parse(fs.readFileSync(file, 'utf8'));
        projects.push({
          id: p.id, name: p.name, stage: p.stage, quality_tier: p.quality_tier,
          format: p.format, review: p.review, updatedAt: p.updatedAt, deliveries: p.deliveries?.length ?? 0,
          resultDetails: readResultDetails(dir),
          path: dir,
        });
      } catch { /* ignore broken project */ }
    }
    projects.sort((a, b) => String(b.updatedAt).localeCompare(String(a.updatedAt)));
    return { ok: true, root: this.root, count: projects.length, projects };
  }

  status(args) {
    if (!args.id) return this.list();
    const { dir, project } = this._read(args.id);
    const dirs = {};
    for (const sub of STANDARD_DIRS) {
      const abs = path.join(dir, sub);
      let count = 0;
      try { count = fs.readdirSync(abs).length; } catch { /* missing */ }
      dirs[sub] = { count, recent: RENDERABLE.includes(sub) ? uniqueList(abs, 8) : [] };
    }
    return { ok: true, project, project_dir: dir, dirs, review: project.review, resultDetails: readResultDetails(dir), deliveries: project.deliveries ?? [] };
  }

  update(args) {
    const { dir, project } = this._read(args.id);
    for (const key of ['stage', 'notes', 'brief', 'quality_tier']) {
      if (args[key] !== undefined) project[key] = String(args[key]);
    }
    if (args.format && typeof args.format === 'object') {
      project.format = { ...project.format, ...args.format };
    }
    this._write(dir, project);
    return { ok: true, project };
  }

  review(args) {
    const { dir, project } = this._read(args.id);
    const gate = String(args.gate ?? '');
    if (!['storyboard', 'final_cut'].includes(gate)) throw new Error('gate 只能是 storyboard 或 final_cut');
    const status = String(args.status ?? '');
    if (!['pending', 'approved', 'rejected', 'skipped'].includes(status)) throw new Error('status 只能是 pending / approved / rejected / skipped');
    const now = nowIso();
    const wasDelivered = project.stage === 'delivered';
    project.review = project.review ?? {};
    project.review[gate] = { status, updatedAt: now, notes: String(args.notes ?? '') };
    if (!wasDelivered) {
      if (gate === 'storyboard') project.stage = status === 'approved' ? 'keyframe_approved' : (status === 'rejected' ? 'storyboard_revise' : (status === 'skipped' ? 'storyboard_skipped' : 'storyboard_review'));
      if (gate === 'final_cut') project.stage = status === 'approved' ? 'final_approved' : (status === 'rejected' ? 'edit_revise' : (status === 'skipped' ? 'final_skipped' : 'final_review'));
    }
    this._write(dir, project);
    try {
      fs.appendFileSync(path.join(dir, 'review', 'review-log.jsonl'), JSON.stringify({ at: now, gate, status, notes: String(args.notes ?? '') }) + '\n', 'utf8');
    } catch { /* ignore */ }
    return { ok: true, project_id: project.id, gate, status, stage: project.stage, review: project.review };
  }

  deliver(args) {
    const { dir, project } = this._read(args.id);
    if (typeof args.source !== 'string' || !args.source.trim()) throw new Error('source 必须是本地文件路径');
    const src = path.resolve(args.source);
    if (!fs.existsSync(src) || !fs.statSync(src).isFile()) throw new Error(`找不到待交付文件：${src}`);
    if (!fs.existsSync(this.outputDir)) fs.mkdirSync(this.outputDir, { recursive: true });
    const ext = path.extname(src);
    let base = (args.output_name ? String(args.output_name) : path.basename(src, ext)).replace(/[<>:"/\\|?*\u0000-\u001f]/g, '_').replace(/[. ]+$/g, '');
    if (ext && base.toLowerCase().endsWith(ext.toLowerCase())) base = base.slice(0, -ext.length);
    let target = path.join(this.outputDir, `${base}${ext}`);
    let suffix = 2;
    while (fs.existsSync(target)) target = path.join(this.outputDir, `${base}-${suffix++}${ext}`);
    fs.copyFileSync(src, target);
    const record = { at: nowIso(), source: src, delivered: target, bytes: fs.statSync(target).size };
    project.deliveries = Array.isArray(project.deliveries) ? project.deliveries : [];
    project.deliveries.push(record);
    this._write(dir, project);
    return { ok: true, delivered_path: target, record };
  }
}
