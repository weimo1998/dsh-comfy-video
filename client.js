window.__ModuleLoader__.load({
  id: '@local/dsh-comfy-video',
  factory(require) {
    const React = require('react');
    const h = React.createElement;
    const PANEL_ID = 'video-production';
    const NS = 'videoProduction';
    const API = '/video-production/api';

    const ZH = {
      panel: '视频生产线',
      subtitle: '本地 AI 视频生产线：ComfyUI 生成 / 增强、外部软件、TTS 与剪辑',
      refresh: '刷新',
      loading: '加载中…',
      error: '错误',
      comfyui: 'ComfyUI',
      online: '在线',
      offline: '离线',
      gpuLock: 'GPU 锁',
      free: '空闲',
      held: '占用中',
      activeJobs: '活动任务',
      queue: '队列',
      vram: '显存',
      createTitle: '发起成片',
      projectName: '项目名',
      namePh: '例如：冬日狐狸短片',
      brief: '创意 brief（主题/剧情/风格/对白/时长要求）',
      briefPh: '写清楚要拍什么、时长、画幅、风格、是否需要配音与字幕…',
      aspect: '画幅',
      quality: '质量档',
      draft: '草稿档',
      final: '终稿档',
      duration: '期望时长（秒，可选）',
      start: '发起成片',
      starting: '正在创建…',
      startHint: '提交后会创建标准项目目录，并在会话中自动把结构化 brief 交给 Agent 执行导演流程。',
      sent: '已创建项目并在会话中发起任务：',
      opened: '已创建项目（未找到会话入口，brief 已复制到剪贴板）',
      jobsTitle: '任务',
      noJobs: '暂无任务',
      active: '进行中',
      recent: '最近任务',
      cancel: '取消',
      cancelled: '已发送取消请求',
      projectsTitle: '项目',
      noProjects: '暂无项目',
      stage: '阶段',
      reviewStoryboard: '分镜审片',
      reviewFinal: '终剪审片',
      approve: '通过',
      reject: '打回',
      pending: '待审',
      approved: '已通过',
      rejected: '已打回',
      skipped: '已跳过',
      skip: '跳过',
      confirmed: '已确认',
      recorded: '已记录',
      notConfirmed: '待确认',
      resultDetails: '结果细节确认',
      preConfirm: '制作前',
      finalConfirm: '交付前',
      openFolder: '打开项目文件夹',
      openOutputFolder: '打开成片目录',
      outputsTitle: '成片与近期输出',
      noOutputs: '暂无输出',
      open: '打开',
      size: '大小',
      updated: '更新于',
      selected: '当前查看',
      briefLabel: 'Brief',
      formatLabel: '规格',
      reviewUpdated: '审片状态已更新',
      outputDir: '成片目录',
      projectsRoot: '项目根目录',
      idleDock: '空闲',
      runningDock: '运行中',
      latestDock: '最近输出',
      openPanel: '打开面板',
      personal: '仅个人学习使用 · 重任务自动串行排队',
      queued: '排队中',
      running: '运行中',
      completed: '已完成',
      failed: '失败',
      cancelled: '已取消',
    };
    const EN = {
      panel: 'Video Studio',
      subtitle: 'Local AI video production: ComfyUI generation/enhancement, creative apps, TTS and editing',
      refresh: 'Refresh',
      loading: 'Loading…',
      error: 'Error',
      comfyui: 'ComfyUI',
      online: 'Online',
      offline: 'Offline',
      gpuLock: 'GPU lock',
      free: 'Free',
      held: 'Held',
      activeJobs: 'Active jobs',
      queue: 'Queue',
      vram: 'VRAM',
      createTitle: 'Start a video',
      projectName: 'Project name',
      namePh: 'e.g. Winter fox short',
      brief: 'Creative brief (theme / story / style / dialogue / duration)',
      briefPh: 'Describe what to make, duration, aspect, style, voice-over and subtitles…',
      aspect: 'Aspect ratio',
      quality: 'Quality',
      draft: 'Draft',
      final: 'Final',
      duration: 'Target duration (seconds, optional)',
      start: 'Start',
      starting: 'Creating…',
      startHint: 'Creates the standard project tree and hands a structured brief to the agent in the conversation.',
      sent: 'Project created and task sent to the conversation: ',
      opened: 'Project created (session entry unavailable; brief copied to clipboard)',
      jobsTitle: 'Jobs',
      noJobs: 'No jobs yet',
      active: 'Active',
      recent: 'Recent jobs',
      cancel: 'Cancel',
      cancelled: 'Cancel requested',
      projectsTitle: 'Projects',
      noProjects: 'No projects yet',
      stage: 'Stage',
      reviewStoryboard: 'Storyboard review',
      reviewFinal: 'Final cut review',
      approve: 'Approve',
      reject: 'Reject',
      pending: 'Pending',
      approved: 'Approved',
      rejected: 'Rejected',
      skipped: 'Skipped',
      skip: 'Skip',
      confirmed: 'Confirmed',
      recorded: 'Recorded',
      notConfirmed: 'Not confirmed',
      resultDetails: 'Result details',
      preConfirm: 'Pre-production',
      finalConfirm: 'Pre-delivery',
      openFolder: 'Open project folder',
      openOutputFolder: 'Open output folder',
      outputsTitle: 'Deliverables & recent outputs',
      noOutputs: 'No outputs yet',
      open: 'Open',
      size: 'Size',
      updated: 'Updated',
      selected: 'Selected',
      briefLabel: 'Brief',
      formatLabel: 'Format',
      reviewUpdated: 'Review updated',
      outputDir: 'Output dir',
      projectsRoot: 'Projects root',
      idleDock: 'Idle',
      runningDock: 'Running',
      latestDock: 'Latest output',
      openPanel: 'Open panel',
      personal: 'Personal learning use only · heavy jobs are serialized',
      queued: 'Queued',
      running: 'Running',
      completed: 'Completed',
      failed: 'Failed',
      cancelled: 'Cancelled',
    };

    const STATUS_KEYS = { queued: 'queued', running: 'running', completed: 'completed', failed: 'failed', cancelled: 'cancelled' };
    const STAGE_HINTS = {
      planning: '规划', storyboard: '分镜', storyboard_review: '分镜待审', keyframe_approved: '分镜通过',
      generating: '生成中', editing: '剪辑中', final_review: '终剪待审', final_approved: '终剪通过',
      edit_revise: '待修改', delivered: '已交付', storyboard_revise: '分镜待改',
      storyboard_skipped: '分镜已跳过', final_skipped: '终剪已跳过', finalizing: '导出中', delivering: '交付中',
    };

    async function apiGet(path) {
      const res = await fetch(API + path, { credentials: 'same-origin' });
      let data = null;
      try { data = await res.json(); } catch { /* ignore */ }
      if (!res.ok) throw new Error((data && data.error) || `HTTP ${res.status}`);
      return data;
    }
    async function apiPost(path, body) {
      const res = await fetch(API + path, {
        method: 'POST', credentials: 'same-origin',
        headers: { 'content-type': 'application/json' }, body: JSON.stringify(body || {}),
      });
      let data = null;
      try { data = await res.json(); } catch { /* ignore */ }
      if (!res.ok) throw new Error((data && data.error) || `HTTP ${res.status}`);
      return data;
    }

    const fmtBytes = (n) => {
      if (!Number.isFinite(n)) return '-';
      if (n >= 1024 ** 3) return (n / 1024 ** 3).toFixed(2) + ' GB';
      if (n >= 1024 ** 2) return (n / 1024 ** 2).toFixed(1) + ' MB';
      if (n >= 1024) return (n / 1024).toFixed(0) + ' KB';
      return n + ' B';
    };
    const fmtDuration = (sec) => {
      if (!Number.isFinite(sec)) return '-';
      if (sec < 60) return sec.toFixed(1) + 's';
      return Math.floor(sec / 60) + 'm ' + Math.round(sec % 60) + 's';
    };
    const fmtTime = (iso) => {
      try {
        const d = new Date(iso);
        const p = (n) => String(n).padStart(2, '0');
        return `${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
      } catch { return ''; }
    };

    const COLORS = {
      text: 'var(--dsw-alias-label-primary)',
      sub: 'var(--dsw-alias-label-secondary)',
      border: 'var(--dsw-alias-border-l1)',
      border2: 'var(--dsw-alias-border-l2)',
      bg1: 'var(--dsw-alias-bg-layer-1)',
      bg2: 'var(--dsw-alias-bg-layer-2)',
      brand: 'var(--dsw-alias-brand-primary)',
      ok: 'var(--dsw-alias-state-success-primary)',
      warn: 'var(--dsw-alias-state-warn-primary)',
      err: 'var(--dsw-alias-state-error-primary)',
      idle: 'var(--dsw-alias-state-idle-primary)',
    };

    const btn = (primary) => ({
      padding: '6px 12px', borderRadius: 8, fontSize: 13, lineHeight: 1.4, cursor: 'pointer',
      border: primary ? '1px solid transparent' : `1px solid ${COLORS.border2}`,
      background: primary ? COLORS.brand : 'transparent',
      color: primary ? 'var(--dsw-alias-bg-base)' : COLORS.text, fontFamily: 'inherit',
    });
    const inputStyle = {
      width: '100%', boxSizing: 'border-box', padding: '7px 10px', borderRadius: 8, fontSize: 13,
      border: `1px solid ${COLORS.border2}`, background: COLORS.bg2, color: COLORS.text, fontFamily: 'inherit',
    };
    const cardStyle = {
      background: COLORS.bg1, border: `1px solid ${COLORS.border}`, borderRadius: 12,
      padding: '16px 18px', marginBottom: 16, boxSizing: 'border-box',
    };
    const badge = (color) => ({
      display: 'inline-block', padding: '1px 8px', borderRadius: 999, fontSize: 12, lineHeight: 1.6,
      color: color || COLORS.sub, border: `1px solid ${color || COLORS.border2}`, whiteSpace: 'nowrap',
    });

    function card(title, right, children) {
      return h('section', { style: cardStyle },
        h('div', { style: { display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 12 } },
          h('div', { style: { fontSize: 15, fontWeight: 600 } }, title),
          right || null),
        children);
    }

    return {
      inject: ['slots', 'locale', 'layout', 'uiWorkspace'],
      apply(ctx) {
        ctx.effect(() => ctx.locale.register(NS, { zh: ZH, en: EN }), 'video-production: dictionaries');
        const t = (key) => {
          try {
            const active = ctx.locale.getSnapshot().active;
            const dict = String(active || '').toLowerCase().startsWith('zh') ? ZH : EN;
            return dict[key] ?? ZH[key] ?? key;
          } catch { return ZH[key] ?? key; }
        };
        const choosePanel = () => {
          try { ctx.layout && ctx.layout.selectPanel(PANEL_ID); } catch { /* ignore */ }
        };
        const startSession = (prompt) => {
          try {
            if (ctx.uiWorkspace && typeof ctx.uiWorkspace.startSession === 'function') {
              ctx.uiWorkspace.startSession(void 0, { prompt, whenDraftExists: 'append' });
              return true;
            }
          } catch { /* fall through */ }
          try { if (navigator.clipboard) navigator.clipboard.writeText(prompt); } catch { /* ignore */ }
          return false;
        };

        function VideoStudioPage() {
          const [state, setState] = React.useState(null);
          const [error, setError] = React.useState(null);
          const [notice, setNotice] = React.useState(null);
          const [tick, setTick] = React.useState(0);
          const [busy, setBusy] = React.useState(false);
          const [selectedId, setSelectedId] = React.useState(null);
          const [form, setForm] = React.useState({ name: '', brief: '', aspect_ratio: '16:9', quality_tier: 'final', duration_seconds: '' });
          const refresh = () => setTick((n) => n + 1);

          React.useEffect(() => {
            let alive = true;
            const load = async () => {
              try {
                const data = await apiGet('/state');
                if (!alive) return;
                setState(data);
                setError(null);
              } catch (e) {
                if (alive) setError(String(e && e.message ? e.message : e));
              }
            };
            load();
            const timer = setInterval(load, 4000);
            return () => { alive = false; clearInterval(timer); };
          }, [tick]);

          const submit = async () => {
            if (busy) return;
            if (!form.brief.trim()) { setError(t('brief') + ' 不能为空'); return; }
            setBusy(true);
            setError(null);
            setNotice(null);
            try {
              const payload = {
                action: 'begin', name: form.name.trim(), brief: form.brief.trim(),
                aspect_ratio: form.aspect_ratio, quality_tier: form.quality_tier,
              };
              const dur = Number(form.duration_seconds);
              if (Number.isFinite(dur) && dur > 0) payload.duration_seconds = dur;
              const res = await apiPost('/action', payload);
              const started = startSession(res.agent_prompt || '');
              setNotice({ kind: 'ok', text: (started ? t('sent') : t('opened')) + res.project_id });
              setSelectedId(res.project_id);
              setForm({ name: '', brief: '', aspect_ratio: form.aspect_ratio, quality_tier: form.quality_tier, duration_seconds: '' });
              refresh();
            } catch (e) {
              setError(String(e && e.message ? e.message : e));
            } finally {
              setBusy(false);
            }
          };

          const act = async (body, okText) => {
            try {
              const res = await apiPost('/action', body);
              setNotice({ kind: 'ok', text: okText || '' });
              refresh();
              return res;
            } catch (e) {
              setError(String(e && e.message ? e.message : e));
              return null;
            }
          };

          const server = state ? state.server || {} : {};
          const jobs = state ? state.jobs || [] : [];
          const active = jobs.filter((j) => j.status === 'queued' || j.status === 'running');
          const recent = jobs.filter((j) => j.status !== 'queued' && j.status !== 'running').slice(0, 6);
          const projects = state ? state.projects || [] : [];
          const outputs = state ? state.outputs || [] : [];
          const selected = projects.find((p) => p.id === selectedId) || null;
          const statusLabel = (s) => ({ queued: t('queued') || '排队中', running: '运行中', completed: '已完成', failed: '失败', cancelled: '已取消' }[s] || s);
          const stageLabel = (s) => STAGE_HINTS[s] || s || '-';
          const reviewColor = (s) => (s === 'approved' ? COLORS.ok : s === 'rejected' ? COLORS.err : s === 'skipped' ? COLORS.idle : COLORS.warn);
          const confirmPart = (rd, prefix) => {
            const skipped = rd[prefix + 'Skipped'];
            const confirmed = rd[prefix + 'Confirmed'];
            return skipped ? t('skipped') : (confirmed ? t('confirmed') : t('notConfirmed'));
          };
          const confirmText = (rd) => {
            if (!rd || !rd.exists) return `${t('preConfirm')}: ${t('notConfirmed')} · ${t('finalConfirm')}: ${t('notConfirmed')}`;
            return `${t('preConfirm')}: ${confirmPart(rd, 'pre')} · ${t('finalConfirm')}: ${confirmPart(rd, 'final')}`;
          };
          const confirmBadge = (rd) => {
            if (!rd || !rd.exists) return `${t('resultDetails')}: ${t('notConfirmed')}`;
            if (rd.preSkipped || rd.finalSkipped) return `${t('resultDetails')}: ${t('skipped')}`;
            if (rd.finalConfirmed) return `${t('resultDetails')}: ${t('confirmed')}`;
            return `${t('resultDetails')}: ${t('recorded')}`;
          };
          const confirmColor = (rd) => (!rd || !rd.exists ? COLORS.warn : ((rd.preSkipped || rd.finalSkipped) ? COLORS.idle : ((rd.preConfirmed || rd.finalConfirmed) ? COLORS.ok : COLORS.warn)));

          const statusCards = h('div', { style: { display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(190px, 1fr))', gap: 12, marginBottom: 16 } },
            [
              { label: t('comfyui'), value: server.running ? t('online') + (server.version ? ' · ' + server.version : '') : t('offline'), sub: server.running ? `${t('vram')} ${server.vram_free_mb ?? '?'} / ${server.vram_total_mb ?? '?'} MB · ${t('queue')} ${server.queue && typeof server.queue === 'object' && !server.queue.error ? `${server.queue.running ?? 0}/${server.queue.pending ?? 0}` : '-'}` : (server.error || '') },
              { label: t('gpuLock'), value: state && state.gpu_lock && state.gpu_lock.held ? t('held') : t('free'), sub: state && state.gpu_lock && state.gpu_lock.held ? (state.gpu_lock.label || '') : (state && state.gpu_lock ? state.gpu_lock.label || '' : '') },
              { label: t('activeJobs'), value: String(active.length), sub: state ? `${t('projectsTitle')} ${projects.length} · ${t('outputsTitle')} ${outputs.length}` : '' },
            ].map((c, i) => h('div', { key: i, style: { ...cardStyle, marginBottom: 0 } },
              h('div', { style: { fontSize: 12, color: COLORS.sub, marginBottom: 4 } }, c.label),
              h('div', { style: { fontSize: 18, fontWeight: 600 } }, c.value),
              h('div', { style: { fontSize: 12, color: COLORS.sub, marginTop: 4, wordBreak: 'break-word' } }, c.sub || ''))));

          const formEl = h('div', null,
            h('div', { style: { display: 'grid', gridTemplateColumns: 'minmax(180px, 1fr) 160px 140px 150px', gap: 10, marginBottom: 10 } },
              h('label', { style: { display: 'flex', flexDirection: 'column', gap: 4, fontSize: 12, color: COLORS.sub } }, t('projectName'),
                h('input', { style: inputStyle, value: form.name, placeholder: t('namePh'), onChange: (e) => setForm({ ...form, name: e.target.value }) })),
              h('label', { style: { display: 'flex', flexDirection: 'column', gap: 4, fontSize: 12, color: COLORS.sub } }, t('aspect'),
                h('select', { style: inputStyle, value: form.aspect_ratio, onChange: (e) => setForm({ ...form, aspect_ratio: e.target.value }) },
                  h('option', { value: '16:9' }, '16:9'), h('option', { value: '9:16' }, '9:16'), h('option', { value: '1:1' }, '1:1'))),
              h('label', { style: { display: 'flex', flexDirection: 'column', gap: 4, fontSize: 12, color: COLORS.sub } }, t('quality'),
                h('select', { style: inputStyle, value: form.quality_tier, onChange: (e) => setForm({ ...form, quality_tier: e.target.value }) },
                  h('option', { value: 'final' }, t('final')), h('option', { value: 'draft' }, t('draft')))),
              h('label', { style: { display: 'flex', flexDirection: 'column', gap: 4, fontSize: 12, color: COLORS.sub } }, t('duration'),
                h('input', { style: inputStyle, type: 'number', min: 1, max: 600, value: form.duration_seconds, onChange: (e) => setForm({ ...form, duration_seconds: e.target.value }) }))),
            h('label', { style: { display: 'flex', flexDirection: 'column', gap: 4, fontSize: 12, color: COLORS.sub, marginBottom: 10 } }, t('brief'),
              h('textarea', { style: { ...inputStyle, minHeight: 74, resize: 'vertical' }, value: form.brief, placeholder: t('briefPh'), onChange: (e) => setForm({ ...form, brief: e.target.value }) })),
            h('div', { style: { display: 'flex', alignItems: 'center', gap: 12, flexWrap: 'wrap' } },
              h('button', { style: { ...btn(true), opacity: busy ? 0.6 : 1 }, disabled: busy, onClick: submit }, busy ? t('starting') : t('start')),
              h('span', { style: { fontSize: 12, color: COLORS.sub } }, t('startHint'))));

          const jobRow = (j, activeRow) => h('div', { key: j.job_id, style: { display: 'flex', alignItems: 'center', gap: 10, padding: '8px 0', borderTop: `1px solid ${COLORS.border}`, flexWrap: 'wrap' } },
            h('span', { style: { ...badge(activeRow ? COLORS.brand : (j.status === 'failed' ? COLORS.err : COLORS.ok)) } }, statusLabel(j.status)),
            h('span', { style: { fontWeight: 500 } }, j.template_title || j.template || j.model_title || '视频任务'),
            h('span', { style: { fontSize: 12, color: COLORS.sub } }, `${j.width || '?'}×${j.height || '?'} ${j.frames ? j.frames + 'f' : ''} ${j.elapsed_seconds != null ? '· ' + fmtDuration(j.elapsed_seconds) : ''}`),
            j.output_path ? h('span', { style: { fontSize: 12, color: COLORS.sub, wordBreak: 'break-all' } }, j.file_name || j.output_path) : null,
            h('span', { style: { flex: 1 } }),
            activeRow ? h('button', { style: btn(false), onClick: () => act({ action: 'cancel', job_id: j.job_id }, t('cancelled')) }, t('cancel')) : null);

          const jobsEl = h('div', null,
            h('div', { style: { fontSize: 12, color: COLORS.sub, marginBottom: 4 } }, t('active')),
            active.length === 0 ? h('div', { style: { fontSize: 13, color: COLORS.sub, padding: '4px 0' } }, t('noJobs')) : active.slice(0, 5).map((j) => jobRow(j, true)),
            recent.length > 0 ? h('div', { style: { fontSize: 12, color: COLORS.sub, margin: '12px 0 4px' } }, t('recent')) : null,
            recent.map((j) => jobRow(j, false)));

          const projectRow = (p) => h('div', { key: p.id, onClick: () => setSelectedId(p.id), style: {
            display: 'flex', alignItems: 'center', gap: 10, padding: '8px 10px', borderRadius: 8, cursor: 'pointer', flexWrap: 'wrap',
            background: selectedId === p.id ? COLORS.bg2 : 'transparent', border: `1px solid ${selectedId === p.id ? COLORS.border2 : 'transparent'}`,
          } },
            h('span', { style: { fontWeight: 600 } }, p.name || p.id),
            h('span', { style: { fontSize: 12, color: COLORS.sub } }, p.id),
            h('span', { style: { ...badge(COLORS.idle) } }, stageLabel(p.stage)),
            p.review && p.review.storyboard ? h('span', { style: { ...badge(reviewColor(p.review.storyboard.status)) } }, `${t('reviewStoryboard')}: ${t(p.review.storyboard.status) || p.review.storyboard.status}`) : null,
            p.review && p.review.final_cut ? h('span', { style: { ...badge(reviewColor(p.review.final_cut.status)) } }, `${t('reviewFinal')}: ${t(p.review.final_cut.status) || p.review.final_cut.status}`) : null,
            h('span', { style: { ...badge(confirmColor(p.resultDetails)) } }, confirmBadge(p.resultDetails)));

          const detail = selected ? h('div', { style: { marginTop: 12, padding: '12px 14px', borderRadius: 10, background: COLORS.bg2 } },
            h('div', { style: { fontSize: 12, color: COLORS.sub, marginBottom: 6 } }, t('selected')),
            h('div', { style: { fontSize: 14, fontWeight: 600, marginBottom: 6 } }, `${selected.name}  ·  ${selected.format ? `${selected.format.resolution} · ${selected.format.fps}fps · ${selected.format.aspect_ratio}` : ''} · ${selected.quality_tier || ''}`),
            selected.brief ? h('div', { style: { fontSize: 13, whiteSpace: 'pre-wrap', marginBottom: 10 } }, h('span', { style: { color: COLORS.sub } }, t('briefLabel') + ': '), selected.brief) : null,
            h('div', { style: { fontSize: 12, color: COLORS.sub, marginBottom: 8 } }, `${t('resultDetails')}: ${confirmText(selected.resultDetails)}`),
            h('div', { style: { display: 'flex', gap: 8, flexWrap: 'wrap', marginBottom: 8 } },
              h('span', { style: { ...badge(reviewColor(selected.review?.storyboard?.status)) } }, `${t('reviewStoryboard')}: ${t(selected.review?.storyboard?.status || 'pending')}`),
              h('span', { style: { ...badge(reviewColor(selected.review?.final_cut?.status)) } }, `${t('reviewFinal')}: ${t(selected.review?.final_cut?.status || 'pending')}`)),
            h('div', { style: { display: 'flex', gap: 8, flexWrap: 'wrap' } },
              h('button', { style: btn(true), onClick: () => act({ action: 'review', project_id: selected.id, gate: 'storyboard', status: 'approved' }, t('reviewUpdated')) }, `${t('reviewStoryboard')} · ${t('approve')}`),
              h('button', { style: btn(false), onClick: () => act({ action: 'review', project_id: selected.id, gate: 'storyboard', status: 'rejected' }, t('reviewUpdated')) }, `${t('reviewStoryboard')} · ${t('reject')}`),
              h('button', { style: btn(false), onClick: () => act({ action: 'review', project_id: selected.id, gate: 'storyboard', status: 'skipped' }, t('reviewUpdated')) }, `${t('reviewStoryboard')} · ${t('skip')}`),
              h('button', { style: btn(true), onClick: () => act({ action: 'review', project_id: selected.id, gate: 'final_cut', status: 'approved' }, t('reviewUpdated')) }, `${t('reviewFinal')} · ${t('approve')}`),
              h('button', { style: btn(false), onClick: () => act({ action: 'review', project_id: selected.id, gate: 'final_cut', status: 'rejected' }, t('reviewUpdated')) }, `${t('reviewFinal')} · ${t('reject')}`),
              h('button', { style: btn(false), onClick: () => act({ action: 'review', project_id: selected.id, gate: 'final_cut', status: 'skipped' }, t('reviewUpdated')) }, `${t('reviewFinal')} · ${t('skip')}`),
              h('button', { style: btn(false), onClick: () => act({ action: 'open_folder', project_id: selected.id }, '') }, t('openFolder')))) : null;

          const projectsEl = h('div', null,
            projects.length === 0 ? h('div', { style: { fontSize: 13, color: COLORS.sub } }, t('noProjects')) : projects.slice(0, 14).map(projectRow),
            detail);

          const outputsEl = h('div', null,
            outputs.length === 0 ? h('div', { style: { fontSize: 13, color: COLORS.sub } }, t('noOutputs')) : inputs(outputs, t));

          return h('div', { style: { height: '100%', overflowY: 'auto', padding: '24px 28px 40px', boxSizing: 'border-box', color: COLORS.text, fontSize: 14, lineHeight: 1.5 } },
            h('div', { style: { maxWidth: 1120, margin: '0 auto' } },
              h('div', { style: { display: 'flex', alignItems: 'flex-start', justifyContent: 'space-between', gap: 12, marginBottom: 14, flexWrap: 'wrap' } },
                h('div', null,
                  h('div', { style: { fontSize: 22, fontWeight: 700, marginBottom: 4 } }, t('panel')),
                  h('div', { style: { fontSize: 12.5, color: COLORS.sub } }, t('subtitle'))),
                h('div', { style: { display: 'flex', gap: 8 } },
                  h('button', { style: btn(false), onClick: () => act({ action: 'open_folder' }, '') }, t('openOutputFolder')),
                  h('button', { style: btn(false), onClick: refresh }, t('refresh')))),
              error ? h('div', { style: { ...cardStyle, borderColor: COLORS.err, color: COLORS.err, padding: '10px 14px' } }, `${t('error')}: ${error}`) : null,
              notice ? h('div', { style: { ...cardStyle, borderColor: COLORS.ok, color: COLORS.ok, padding: '10px 14px' } }, notice.text) : null,
              state === null && !error ? h('div', { style: { ...cardStyle, color: COLORS.sub } }, t('loading')) : null,
              statusCards,
              card(t('createTitle'), null, formEl),
              card(t('jobsTitle'), null, jobsEl),
              card(t('projectsTitle'), null, projectsEl),
              card(t('outputsTitle'), null, outputsEl),
              h('div', { style: { fontSize: 11.5, color: COLORS.sub, marginTop: 4, wordBreak: 'break-all' } },
                `${t('outputDir')}: ${state?.output_dir || ''}  ·  ${t('projectsRoot')}: ${state?.projects_root || ''}`),
              h('div', { style: { fontSize: 11.5, color: COLORS.sub, marginTop: 6 } }, t('personal'))));
        }

        function inputs(outputs, tt) {
          const latestVideo = outputs.find((o) => /\.(mp4|mov|webm|mkv)$/i.test(o.name));
          return h('div', null,
            latestVideo ? h('video', { key: latestVideo.path, controls: true, preload: 'metadata', src: `${API}/file?path=${encodeURIComponent(latestVideo.path)}`, style: { width: '100%', maxHeight: 360, borderRadius: 10, background: '#000', marginBottom: 10 } }) : null,
            outputs.map((o) => h('div', { key: o.path, style: { display: 'flex', alignItems: 'center', gap: 10, padding: '7px 0', borderTop: `1px solid ${COLORS.border}`, flexWrap: 'wrap' } },
              h('span', { style: { fontWeight: 500, wordBreak: 'break-all' } }, o.name),
              h('span', { style: { fontSize: 12, color: COLORS.sub } }, `${fmtBytes(o.bytes)} · ${fmtTime(o.modifiedAt)}`),
              h('span', { style: { flex: 1 } }),
              h('a', { href: `${API}/file?path=${encodeURIComponent(o.path)}`, target: '_blank', rel: 'noreferrer', style: { ...btn(false), textDecoration: 'none', color: COLORS.text } }, tt('open')))));
        }

        function Dock() {
          const [state, setState] = React.useState(null);
          React.useEffect(() => {
            let alive = true;
            const load = async () => {
              try {
                const data = await apiGet('/state');
                if (alive) setState(data);
              } catch { /* keep previous */ }
            };
            load();
            const timer = setInterval(load, 4000);
            return () => { alive = false; clearInterval(timer); };
          }, []);
          const jobs = (state && state.jobs) || [];
          const active = jobs.find((j) => j.status === 'queued' || j.status === 'running');
          const latest = state && state.outputs && state.outputs.length > 0 ? state.outputs[0] : null;
          const style = {
            display: 'flex', alignItems: 'center', gap: 10, flexWrap: 'wrap', padding: '5px 10px', fontSize: 12,
            color: COLORS.sub, border: `1px solid ${COLORS.border}`, borderRadius: 10, background: COLORS.bg1,
            marginTop: 6, width: 'fit-content', maxWidth: '100%',
          };
          return h('div', { style },
            h('style', null, '@keyframes vp-progress { 0% { left: -35%; } 100% { left: 105%; } }'),
            h('button', { style: { ...btn(false), padding: '3px 9px', fontSize: 12 }, onClick: choosePanel }, '🎬 ' + t('panel')),
            active ? h('span', { style: { color: COLORS.text, display: 'inline-flex', alignItems: 'center', gap: 6 } },
              h('span', { style: { position: 'relative', display: 'inline-block', width: 90, height: 4, background: COLORS.bg2, borderRadius: 2, overflow: 'hidden' } },
                h('span', { style: { position: 'absolute', top: 0, height: 4, width: '35%', background: COLORS.brand, borderRadius: 2, animation: 'vp-progress 1.4s linear infinite' } })),
              `${active.template_title || active.template || '视频任务'} · ${active.status === 'queued' ? '排队中' : '运行中'} · ${fmtDuration(active.elapsed_seconds || 0)}`) : h('span', null, t('idleDock')),
            latest ? h('span', null, `${t('latestDock')}: ${latest.name}`) : null);
        }

        function VideoIcon({ size }) {
          return h('svg', { viewBox: '0 0 24 24', width: size || 20, height: size || 20, fill: 'none', stroke: 'currentColor', strokeWidth: 1.6, strokeLinecap: 'round', strokeLinejoin: 'round', 'aria-hidden': true },
            h('rect', { x: 3, y: 6, width: 18, height: 14, rx: 2.5 }),
            h('path', { d: 'M3 10h18' }),
            h('path', { d: 'M7 6l2-3 3 3 3-3 2 3' }),
            h('path', { d: 'M10.5 12.5v4l3.5-2z', fill: 'currentColor' }));
        }

        ctx.slots.inject('main', () => ctx.slots.register({ name: 'main', key: PANEL_ID, locale: NS }, VideoStudioPage));
        ctx.slots.inject('sidebar.panellist', () => ctx.slots.register({
          name: 'sidebar.panellist', id: PANEL_ID, order: 20, locale: NS, label: () => t('panel'),
        }, VideoIcon));
        ctx.slots.inject('conversation.composer.dock', () => ctx.slots.register({
          name: 'conversation.composer.dock', id: 'video-production-dock', order: 20, locale: NS,
        }, Dock));
      },
    };
  },
});
