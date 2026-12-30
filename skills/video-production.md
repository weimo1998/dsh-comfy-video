# 本地 AI 视频生产线 — 导演级总控（video-production）

**触发**：用户要“做一条视频 / 短片 / 成片 / 预告 / 广告 / PV / 多镜头视频”，或要基于 ComfyUI、PR、AE、PS、剪映、C4D、Blender、UE 完成端到端视频产出时加载本技能。细节模型与模板见技能 `comfyui-video`。

## 默认规格（用户已确认）

- 默认画幅 **16:9 / 1920×1080**；未说明时的母版 **25fps**，可另交付 50fps 流畅版（H3 24fps 素材先重定时到 25fps 再 RIFE ×2 到 50fps）；4K 仅在用户要求时做。
- **双档**：草稿档（HyperFlow 4–8 步 / FastH3 / LTX，约 1–3 分钟/镜）；终稿档（H3 20 步原版或 Ref2VA → SeedVR2 7B（未启用则 3B）超分 → RIFE → 音轨/配乐）。
- 单镜 5–15 秒（H3 帧数 17k+5，124–362 @24fps）；超过 15 秒拆镜头、硬切或转场。
- **两个审片点**：① 分镜/关键帧（分镜表 + 联系表 JPG）；② 终剪（1080p 低码率预览 MP4）。确认后才跑最贵的超分/插帧/母版导出。用户说“直接出片/直接交付”时可跳过这两个审片点：调用 `video_project action="review" ... status="skipped"`（notes 注明 `skipped-by-user`；面板显示“已跳过”），不要留在 pending；但**交付前的自动 `/grilling` 结果细节确认**仍执行（除非用户明确说“不用确认，直接交付”）。
- 仅个人学习用途；不要商用发布；不要绕过软件许可/登录/会员。
- 默认中文对白 + 中文字幕 SRT（不烧录；需要时在 PR/AE/剪映里烧录）。
- 重任务（ComfyUI 生成/超分/插帧、渲染、导出、TTS 推理）全部串行——插件自动加 GPU 锁；不要并行提交多个重任务。

## 自动 `/grilling` 结果细节确认（默认开启，强制执行）

**每个项目自动执行，用户不需要手动输入 `/grilling`。** 通过 `skill` 工具加载 `grilling` 技能，严格按 grilling 的“设计树 + 按轮次提问 + 每题给推荐答案”格式进行；每轮等用户回答后再问下一轮，不得跳过等待直接开工/交付。结果写入 `<project>/review/result_details.md`（分「制作前确认」「交付前确认」，注明 skipped-by-user）。

### A. 制作前 — 结果规格确认

- 触发：项目创建后、进入分镜/关键帧/生成之前自动执行。
- 至少覆盖：
  1. **交付物**：1080p25 母版、50fps 流畅版、4K、SRT、海报/封面、联系表、验收报告、工程文件；是否复制到成片目录。
  2. **内容与结构**：时长、镜头数/节奏、故事/旁白/对白、角色/场景一致性、参考图、必须出现/禁止出现的内容。
  3. **画面规格**：画幅 16:9 或竖屏、分辨率、fps、质量档（草稿/终稿）、色调/风格/包装；是否需要 3D 资产（`pixal3d` / `trellis2` 等）或外部软件。
  4. **声音与字幕**：旁白/对白语言与音色（VoxCPM2 / 克隆 / Edge）、BGM、原生音效、响度；字幕只交 SRT 还是烧录。
  5. **限制/完成标准**：截止时间、显存/时长限制、可接受的替代方案、什么算“完成”。
- 每题给出推荐答案（可引用上面的默认规格）；把用户确认的全部细节写入 `review/result_details.md`。**结果细节未确认前不要进入分镜/生成**；用户明确说“不用确认/直接出片/按默认”时，记录 `skipped-by-user` 后按默认规格继续。

### B. 交付前 — 成片结果确认

- 触发：粗剪/终剪预览完成后、`video_project action="deliver"` 之前自动再次加载 `grilling` 技能。
- 先实测并列出**事实**（不要凭记忆）：ffprobe（分辨率/帧率/帧数/时长/编码/音频/声道/大小）、响度/峰值、镜头清单与每镜时长、抽帧/联系表检查结果、旁白/BGM/字幕（条数、时间轴）、交付文件清单、已知限制与降级记录。
- 用 grilling 格式确认**实际结果细节**：时长/镜头顺序/画面/音色/字幕/响度/文件名与交付清单是否符合预期、有哪些要改的点；每题给推荐确认答案，等待用户明确确认或修改意见。
- 用户确认后才 `video_project action="deliver"`；有修改则修正并重新核验、再确认。**“直接出片”只跳过 storyboard/final_cut 两个审片门（`status="skipped"`），不跳过交付前的自动结果细节确认**；只有用户在同一句明确说“不用确认，直接交付”时，才在 `review/result_details.md` 记 `result_detail_grill: skipped-by-user` 后交付。
- 在终剪审片记录或项目 notes 写明 `result details confirmed (review/result_details.md)`，或 skipped-by-user。

## 工具速查

| 工具 | 用途 |
|---|---|
| `video_project` | action: create / list / status / update / review / deliver。项目目录、阶段、审片门、交付。 |
| `comfy_video_templates` | 查看 ComfyUI 工作流模板与约束（先查）。 |
| `comfy_video_generate` | 文生视频（H3 / FastH3 / LTX）。 |
| `comfy_video_workflow` | 模板工作流：`ideogram_t2i`（关键帧/海报）、`h3_i2v` / `h3_flf` / `h3_ref2v`、`hyperflow_*`、`fasth3_r2v`、`hunyuan15_t2v`、`wan22_5b_i2v`、`vace_v2v`、`ace_step_music`、**3D：`pixal3d`（PBR，首选）/ `trellis2`（PBR）/ `hunyuan3d_2_1`（白模）/ `triposplat`（SPZ+网格）/ `direct3d_v3`（网格精修）**、`seedvr2_upscale`（终稿超分）、`rife_interpolate`、`relayvsr_upscale`（⚠️ 仅快速预览，输出发灰/低对比，禁用于终稿）。 |
| `comfy_video_wait` / `comfy_video_status` / `comfy_video_cancel` | 等待/状态/取消。提交后返回 queued/running 时只 wait 同一 job_id，不要重复提交。 |
| `video_tts` | 本地/在线配音：text, output, engine(voxcpm 默认 | dots | edge), language, speaker_desc, ref_audio/ref_text, instruct, voice。 |
| `video_asr` | ASR/字幕：action=transcribe|subtitles，input（音视频路径），output（json/srt 路径），script（可选，提供剧本则只做对齐），language。 |
| `blender_run` / `c4d_run` / `ue_run` / `ae_run` / `ps_run` / `premiere_run` / `jianying_run` | 外部软件适配器：action + params（详见各工具描述与 tools/apps/*/README.md）。首次用某软件先 action="probe"。 |
| ffmpeg / ffprobe（通过 pwsh 或 `pwsh` 工具） | 抽帧、拼接、重定时、缩放裁切、响度处理、校验。 |

> 适配器 `action` 示例：`ae_run action="render" params={project, comp, output}`；`premiere_run action="run_script" params={script, json_args}`；`blender_run action="render_scene" params={blend, output, resolution:"1920x1080", fps:24}`。执行前先 `probe`；出错先看返回的 `error` 与日志路径。

## 标准流程（SOP）

### 0. 建/接项目

- 新项目：`video_project action="create" name="<短名>" brief="<需求原文+你的理解>" aspect_ratio="16:9" resolution="1920x1080" fps=25 quality_tier="final"`。默认 16:9/1920×1080。记录返回的 `project.id` 与 `project_dir`。
- 继续项目：`video_project action="list"` / `status id="<id>"` 看已有目录、阶段、审片状态。
- 建项后立即执行「自动 `/grilling` 结果细节确认 — 制作前」（见上），把确认结果写入 `<project>/review/result_details.md` 后，再进入第 1 步。

### 1. 剧本与分镜（写文件）

- 在 `<project>/script/` 写 `script.md`（故事/旁白/对白/时长）与 `shots.json`（结构化分镜）。
- `shots.json` 每个镜头至少含：`id`（s01…）、`seconds`、`purpose`、`mode`（t2v / i2v / flf / r2v / vace / 3d / title）、`prompt_en`（英文电影化提示词，含镜头运动、光线、Audio: …）、`template`（计划使用的 comfy 模板）、`width/height/frames`、`first_frame/last_frame/reference_images`（相对项目路径）、`dialogue[]`、`sfx/music`。
- **故事原则**：30 秒成片一般 5–8 个镜头（每镜 2–5 秒）；角色/场景跨镜一致（固定参考图 + 同一 seed 策略 + 描述一致）。先定角色参考图（用户素材或 `ideogram_t2i` 生成）。

### 2. 关键帧与分镜审片

- 生成关键帧（`ideogram_t2i`，`output_dir=<project>/keyframes`，默认 1920×1088/12步，可关 `magic_prompt`）或使用用户提供的图；作为后续 `first_frame` / 参考图。
- 做联系表 JPG（可用 ffmpeg 或 Python/PIL 脚本 → `<project>/review/storyboard-contact-sheet.jpg`），并把分镜表写为 `<project>/review/storyboard.md`。
- `video_project action="review" id="<id>" gate="storyboard" status="pending"`，用 `present` 呈现联系表与分镜表，向用户说明计划后结束本轮等待确认（除非用户已说“直接出片/直接交付”）。
- 用户通过：`video_project action="review" ... status="approved"`；打回：`status="rejected"` 并按意见修改分镜后重新送审；用户说直接出片/直接交付：`status="skipped"` + notes `skipped-by-user`（阶段变为 `storyboard_skipped`）。`video_project action="update" stage="generating"`。

### 3. 生成镜头（终稿优先）

- **AI 镜头**：`comfy_video_workflow`（或 `comfy_video_generate` 指定 `model:"minimax_h3"`）。`output_dir=<project>/shots`，`output_name=sXX_<template>`。
- **3D 资产（按需）**：`comfy_video_workflow template="pixal3d" image="<关键帧或设定图>" output_dir="<project>/3d" output_name="hero_model"` 生成带 PBR 贴图的 GLB（或 `trellis2` 备选；快速白模用 `hunyuan3d_2_1`）；已有粗网格可用 `direct3d_v3`（`mesh` + `front_image`）精修；`triposplat` 可快速出 3DGS+网格。生成的 GLB 可再导入 `blender_run` / `c4d_run` / `ue_run` 做镜头。
  - 纯文生：`comfy_video_generate`（`model:"minimax_h3"`，width 1344 height 768，frames 124/243，audio true）或 `comfy_video_workflow template="hyperflow_t2v"`（快速）。
  - 图生/首尾帧：`h3_i2v` / `h3_flf`（20 步原版）；草稿可用 `hyperflow_i2v/flf` 4–6 步。
  - 角色一致：`h3_ref2v`（1–9 张参考图，`<Picture 1>` 标签，`ref_image_size:"max"` 更保真但慢）或快速 `fasth3_r2v`。
  - 提交后若 queued/running：`comfy_video_wait job_id="…" seconds=120` 循环到 completed/failed，绝不重复提交；完成后核对 resolution/frames/audio。
- **3D 镜头**（按需）：用 `blender_run` / `c4d_run` / `ue_run` 渲染到 `<project>/3d/`。调用前先 probe；给出明确脚本/场景/输出参数。Blender 的 `render_scene` 可把帧序列封装成 mp4；复杂工程先写脚本到 `<project>/script/` 再 `run_script`。
- **配音**：每句对白 `video_tts text="…" output="<project>/audio/tts/sXX_l1.wav" engine="voxcpm" language="Chinese" speaker_desc="<角色音色>"`（固定角色参考音/描述；Edge 只作草稿；可 `ref_audio` 克隆）。逐句生成便于对口型与剪辑。
- **配乐**：`comfy_video_workflow template="ace_step_music" prompt="<风格/情绪/乐器>" lyrics="<可选>" duration_seconds=<整片时长> output_dir="<project>/audio" output_name="bgm"`；生成 flac。
- **字幕**：有对白就 `video_asr action="subtitles" input="<project>/audio/voice_full.wav（或成片）" output="<project>/review/dialogue.srt" script="<剧本>"`；无剧本则 ASR 识别。保留 SRT 交付。
- 阶段更新：`video_project action="update" stage="generating"` → 完成 `stage="editing"`。

### 4. 增强与母版规格（终稿档）

- **超分**：对每个 AI 镜头 `comfy_video_workflow template="seedvr2_upscale" video="<abs shots file>" seedvr_model="7b" multiplier=2 overlap=4 keep_audio=true output_dir="<project>/enhanced" output_name="sXX_sr"`。优先 7B（质量），太慢或 OOM 改 3B。
- **重定时/缩放**：ffmpeg 把 24fps 素材轻微加速到 25fps（`setpts=25/24*N/(25*TB)` 或 `-vf setpts=N/(25*TB) -r 25`），Lanczos 缩放到 1920×1080（`scale=1920:1080:flags=lanczos:force_original_aspect_ratio=increase,crop=1920:1080`）。在 `<project>/enhanced/` 生成 25fps 母版素材。
- **50fps 流畅版（按需）**：25fps 素材再 `comfy_video_workflow template="rife_interpolate" video="…" multiplier=2 fps=50 keep_audio=true`，输出到 `<project>/enhanced/…_50fps.mp4`。不要用 ffmpeg minterpolate 做正式成片。**RIFE 2× 输出为 2N-1 帧（如 324→647，12.94s，差 1 帧/0.02s）**；母版与 50fps 版要同长时用 ffmpeg 克隆末帧 + 补齐音轨到源时长（见文末实战经验），并回读帧数。
- 音频统一：`ffmpeg` 混音（对白 + BGM + 音效，BGM 自动压低可 `sidechaincompress` 或 `loudnorm=I=-14:TP=-1.5:LRA=11`），至少做响度标准化与峰值保护；H3 原生音轨可保留，若与配音冲突以配音为准并降低原声音量。

### 5. 包装与剪辑

- **PS**：海报/标题卡/图文包装（`ps_run action="run_script" params={script:"<project>/script/xxx.jsx", json_args:{...}}`），产物进 `<project>/keyframes` 或 `edit`。
- **AE**：片头/字幕/转场/合成（`ae_run action="render" params={project:"<aep>", comp:"…", output:"<project>/edit/ae_title.mp4"}`；先用 `run_script` 建 .aep 或复制脚本模板）。
- **Premiere（主力精剪）**：用 `premiere_run`。先 `action="probe"` / `"start"`，再 `run_script`（自定义 JSX，通过 `json_args` 传入镜头列表/输出路径）或 `smoke_edit`/`render`。导出 `<project>/edit/roughcut_v1.mp4` 或 `final/…`。若 Premiere 不可用，用 ffmpeg concat 做等价粗剪并在报告里注明。
- **剪映（快剪/模板补充）**：`jianying_run action="probe"` → `drafts` 查草稿 → `export`（Hub MCP 原生导出）为竖屏快剪/模板版；如要新建/编辑草稿超出适配器能力，用 CUA 界面自动化兜底（先加载 `computer-use` 技能）或让用户手动。不要修改用户原草稿（适配器默认备份）。
- **粗剪预览**：用 ffmpeg 生成 1080p 低码率预览（如 `-crf 28 -preset fast`，带时间码叠加可选）→ `review/roughcut_preview.mp4`。

### 6. 终剪审片与交付

- 终剪预览完成后，先自动加载 `grilling` 技能执行「交付前成片结果确认」（事实来自 ffprobe/抽帧/响度/字幕/文件清单），得到用户确认/修改意见后再做 final_cut 审片或交付。
- `video_project action="review" id="<id>" gate="final_cut" status="pending"`；用 `present` 给出 `<project>/review/roughcut_preview.mp4` 与 SRT；简要说明镜头、时长、音轨、字幕。结束本轮等确认（除非用户说直接出片/直接交付）。用户说直接交付：`status="skipped"` + notes `skipped-by-user`（阶段 `final_skipped`），并在 `review/result_details.md` 第二节记录跳过。
- 通过后：导出母版（1920×1080 / 25fps；需要时 4K / 50fps），核对 ffprobe（分辨率、帧率、帧数、编码、音频、时长）、响度、字幕；RIFE 50fps 版需与母版时长对齐（见文末）。
- `video_project action="deliver" id="<id>" source="<母版路径>" output_name="<项目名>-1080p25-终稿"` 复制到成片目录；再用 `present` 交付成片、SRT、海报（如有），并逐文件交付 50fps、联系表、验收报告、工程 zip。
- `video_project action="update" id="<id>" stage="delivered" notes="…"`（交付后把审片门补记为 skipped 不会回退 `delivered`）。

## 质量自检（交付前逐项确认）

- [ ] 成片：分辨率/帧率/时长/编码正确；无黑帧/卡帧（抽帧或用 ffprobe 检查）；镜头间切换干净。
- [ ] 音频：对白清晰、BGM 不盖人声、无削波、响度达标；音画同步。
- [ ] 字幕：时间轴正确、错别字已校；SRT 与成片同帧率；需要烧录时已处理。
- [ ] 一致性：角色/场景/服装跨镜一致（参考图/描述一致）。
- [ ] 文件：最终成片在成片目录；项目目录结构完整可回溯；审片记录已写入。
- [ ] 自动 `/grilling`：制作前与交付前均已确认；回答、修改与 skipped-by-user 均写入 `review/result_details.md`；未确认项已解决或显式接受。
- [ ] 审片门状态已记录：`approved` / `rejected` / `skipped`；跳过的审片门用 `skipped`（notes 写 skipped-by-user），不留在 pending。

## 失败与降级

- 工具失败先读 `error`、`log` 路径；同一方案重试至多 1 次，之后换更稳方案（HyperFlow 4–8 步 / SeedVR2 3B / ffmpeg 回退），并在最终报告如实说明。
- ComfyUI 返回 `failed`/OOM：降分辨率/帧数或换 fast/ltx；不要重复提交仍在运行的 job。
- 外部软件启动慢/被弹窗阻塞：如实报告并请用户处理（许可/登录/会员），不要尝试绕过；可用其它软件或 ffmpeg 完成可比产出。
- 用户中途要求“直接出片/直接交付”：跳过的审片门用 `video_project action="review" ... status="skipped"` 记录（notes 写 `skipped-by-user`），并在 `review/result_details.md` 记录；仍做质量自检并交付。
- 结果细节确认未完成、或用户提出的修改未落实时，不要 `deliver`/`present` 终稿（除非用户明确说“不用确认，直接交付”）。

## 实战经验（2026-12-30 全流程演示沉淀）

- **RIFE 2× 帧数对齐**：源 N 帧经 `rife_interpolate multiplier=2` 输出 2N-1 帧（如 324→647 帧，12.94s）。需与母版同为 12.96s 时：`ffmpeg -i rife.mp4 -filter_complex "[0:v]tpad=stop_mode=clone:stop_duration=0.02[v];[0:a]apad[a]" -map "[v]" -map "[a]" -t <源时长> -r 50 -c:v libx264 -preset medium -crf 15 -pix_fmt yuv420p -c:a aac -b:a 192k -movflags +faststart out.mp4`，并回读帧数（648 帧 @50fps）与响度。
- **Adobe 适配器**：`ae_run run_script` 保存 `.aep` 前先确保目标目录存在（目录缺失时保存失败不报错）；AE 渲染日志提示“缺失字体”时要用抽帧核对实际字形/文本是否正常。PS `app.documents.add` 的 `DocumentFill` 用 `WHITE`/`TRANSPARENT`（没有 `BLACK`）。JSX 源保持 ASCII，中文通过 `json_args` 传入。
- **Blender 5.0**：`world.use_nodes = True` 不会自动带 Background 节点，需手动建 `ShaderNodeBackground` 接 `World Output`；Action 不再有 `fcurves`，逐帧 `keyframe_insert` 最稳。CPU 转台可用透明胶片 + 阴影捕获（`is_shadow_catcher`），再用 ffmpeg overlay 合成到星云背景。
- **Premiere 合片**：先把各镜归一化为同一分辨率/帧率的 H.264 片段（如 1920×1080/25fps、无音轨），再用 `Sequence_HD_1080p_25.sqpreset` 建序列；`sequence.insertClip(item, time, 0, 0)` 顺序铺 V1、`audioTracks[0].insertClip(bgm, t0)` 铺 A1；导出后必须 ffprobe + loudnorm 复核。参考实现见 `projects\20261230_全流程演示\script\pr_build_edit.jsx`。
- **联系表/打包**：PIL 联系表配置 JSON 必须是无 BOM UTF-8（PowerShell 5.1 `Set-Content -Encoding UTF8` 会带 BOM，导致 Python `json` 报错）；交付时把工程目录打包 zip，并逐文件 `video_project deliver`。
- **面板确认状态**：`video_project status/list` 会返回 `resultDetails`（读取 `review/result_details.md` 的制作前/交付前 已确认/已跳过）；面板项目徽标会显示「结果细节确认」状态，并可直接点“跳过”记录 skipped 审片门。
