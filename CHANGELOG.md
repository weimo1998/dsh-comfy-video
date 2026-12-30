# Changelog

## 2.1.0 — 2026-12-30

首个公开发布版（`dsh-comfy-video`，MIT）。

### 视频生产线流程
- `video-production` 技能默认自动执行 `/grilling` 结果细节确认：制作前确认成片规格与交付物，交付前基于 ffprobe、抽帧、响度、字幕与文件清单确认实际结果，记录写入 `review/result_details.md`。
- 审片门 `storyboard` / `final_cut` 新增 `skipped` 状态；用户明确“直接出片/直接交付”时记录跳过，不再悬挂为 pending。
- 面板项目列表与详情显示「结果细节确认」状态；审片按钮支持跳过。
- 新增 RIFE 2× 输出为 `2N-1` 帧时的补齐方案与验收经验。

### ComfyUI 工作流
- `comfy_video_workflow` 共 24 个模板：图生视频、首尾帧、参考生视频、文生视频、音乐、文生图、超分、插帧、音频驱动口型，以及 5 个 3D 建模模板（`pixal3d`、`trellis2`、`hunyuan3d_2_1`、`triposplat`、`direct3d_v3`）。
- 3D 模板输出 GLB/SPZ，TripoSplat 同时导出时通过 `output_files` 列出全部文件。

### 可移植性
- 发布包移除本机绝对路径与调试／验收日志；默认路径可通过环境变量或插件配置覆盖。
- TTS/ASR Python、模型目录可独立配置。
- GPU 串行锁默认位于系统临时目录，也可由 `DSH_GPU_LOCK_DIR` / `VIDEO_GPU_LOCK` 指定。
- 工作流模板随插件包分发，不再回退到开发机路径。

## 2.0.0

- 内部开发版：项目管理、审片面板、外部创意软件适配、GPU 锁、24 个工作流模板与导演级技能。
