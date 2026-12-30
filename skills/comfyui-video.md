# 本地 ComfyUI 视频生成与增强（模型/模板选择、等待与下载）

本地 ComfyUI 0.50.0 运行在 http://127.0.0.1:8188 ，RTX 5080 16GB VRAM + 95GB RAM。
插件提供 6 个原有工具 + `comfy_video_workflow` / `comfy_video_templates`，全部 GPU 任务自动走全局互斥锁（一次只跑一个重任务）。

> 完整成片请加载并遵循 `video-production`：其中包含自动 `/grilling` 结果细节确认（制作前 + 交付前），无需用户手动输入 `/grilling`。

## 工具一览

| 工具 | 用途 |
|---|---|
| `comfy_video_generate` | **仅文生视频**。model 默认 auto：minimax_h3(20步原版最高画质) → fast_h3_v2(8步 NVFP4) → ltx25(最快/4秒短镜/1080p)；preset/duration/width 等见既有参数。 |
| `comfy_video_workflow` | **通用模板工作流**：图生视频 / 首尾帧 / 参考生视频 / HyperFlow 快速 / Hunyuan / Wan / VACE / 音乐 / 文生图 / **3D（hunyuan3d_2_1 / pixal3d / trellis2 / triposplat / direct3d_v3）** / SeedVR2 超分 / RIFE 插帧 / RelayVSR 超分。 |
| `comfy_video_templates` | 只读列出全部模板、素材要求、默认步数与约束。先查它。 |
| `comfy_video_wait` | 等一个 job_id 结束（不重提）。封顶 300 秒/次，可反复调。 |
| `comfy_video_status` | 服务/显存/队列/模型/最近任务总览；带 job_id 刷新该任务。 |
| `comfy_video_cancel` | 取消排队或中断运行中的任务（仅在明确要取消时）。 |
| `comfy_video_models` | 原有 T2V 模型目录（安装状态/预设/实测）。 |
| `comfy_video_install_model` | 后台分片下载缺失模型（断点续传）。 |

**流程铁律**：
1. 提交后返回 `queued`/`running` 就调 `comfy_video_wait(job_id)`，**绝不重复提交同一请求**；超时继续等同一 job_id。
2. 返回 `completed` 时 `output_path` 才是最终文件；把它 `present` 或交给剪辑。
3. 返回 `failed` 原样报告错误；OOM/失败时降分辨率或帧数、减 steps、或换更稳的模板。

## 模板速查（`comfy_video_workflow`）

| template | 干什么 | 必填素材/参数 | 默认/要点 |
|---|---|---|---|
| `h3_i2v` | H3 20 步第一帧图生视频（原生音频） | prompt + `first_frame` | 默认 960×544/124 帧；**终稿用 1344×768** | 
| `h3_flf` | H3 20 步首尾帧（FLF2V） | prompt + `first_frame` + `last_frame` | 同上 |
| `h3_ref2v` | H3 Ref2VA 参考生视频（1–9 张参考图） | prompt（用 `<Picture 1>` 指代）+ `reference_images[]` | 20 步；`ref_image_size:"max"` 更慢但更保真 |
| `hyperflow_t2v` | HyperFlow H3 Flash 文生视频（带音频） | prompt | 默认 8 步；可选 4/6/8；快 |
| `hyperflow_i2v` | HyperFlow 图生视频 | prompt + `first_frame` | 同上 |
| `hyperflow_flf` | HyperFlow 首尾帧 | prompt + `first_frame` + `last_frame` | 同上 |
| `hyperflow_r2v` | HyperFlow 参考图（1–2 张） | prompt + `reference_images[]` | 同上 |
| `fasth3_r2v` | FastH3 OmniRef 8 步参考图（1–9 张） | prompt + `reference_images[]` | 快；shift 12/3 + VSA |
| `hunyuan15_t2v` | HunyuanVideo 1.5 720p 文生视频（无音频） | prompt（+negative_prompt） | 1280×720/121 帧；慢，备选 |
| `wan22_5b_i2v` | Wan 2.2 TI2V-5B 图生视频（无音频） | prompt + `first_frame` | 1280×704/121 帧；Apache 备选 |
| `vace_v2v` | Wan VACE 14B 视频重演（驱动视频+参考图） | prompt + `control_video`（+`reference_image`） | 默认 720×720/81 帧/16fps/4 步 |
| `ideogram_t2i` | Ideogram 4.6 文生图（关键帧/海报，擅长文字） | prompt | 默认 1920×1088/12 步；`magic_prompt` 默认 true；个人学习用途（非商用许可） |
| `hunyuan3d_2_1` | Hunyuan3D 2.1 单图→3D 白模（GLB） | `image` | 30 步、latent 4096、octree 256；约 35s；**无贴图**；可调 `latent_resolution/octree_resolution/threshold/algorithm/steps` |
| `pixal3d` | Pixal3D 单图→PBR 3D 模型（GLB，4K 贴图） | `image` | 约 65s；VRAM 约 13.8GB；首选成品；`seed` 可复现 |
| `trellis2` | TRELLIS.2 单图→PBR 3D 模型（GLB） | `image` | 约 80s；与 Pixal3D 共用依赖；VRAM 约 14.8GB |
| `triposplat` | TripoSplat 单图→3D 高斯泼溅（SPZ）+ 网格 GLB | `image` | 默认 20 步、`num_gaussians=262144`；约 25s；`export_mesh=false` 只出 SPZ；结果同时给 `output_files` |
| `direct3d_v3` | Direct3D-V3 粗网格精修（GLB 白模） | `mesh` + `front_image` | 512→1024→1536 三阶段（15 步/阶段）；约 95s；网格需与正面图朝向对齐 |
| `ace_step_music` | ACE-Step 1.5 音乐生成 | prompt(tags)；`lyrics` 可选 | `duration_seconds` 5–240（默认 30）；`format` flac/mp3/opus |
| `seedvr2_upscale` | SeedVR2 视频超分/修复 | `video`（本地路径） | `multiplier` 默认 2；`seedvr_model` 3b/7b（7b 已实测）；`overlap` 4；颜色 lab；**时序分块已内置 auto** |
| `rife_interpolate` | RIFE 视频插帧 | `video` + `fps`（目标帧率） | `multiplier` 2–4；24fps×2→`fps:48`；25×2→50；保留原音轨；⚠️ 2× 输出为 2N-1 帧（少 1 帧，差 0.02s@50fps），需与源时长对齐时用 ffmpeg 克隆末帧+补音频到源时长（见 `video-production` 实战经验） |
| `relayvsr_upscale` | RelayVSR 2× 超分（⚠️ 仅快速预览） | `video` | 默认 detail 1.0；2s 小片 3.7s；仅 x2 权重；**本机实测输出发灰/低对比/伪影，未达终稿质量，终稿用 seedvr2_upscale** |
| `wan22_s2v` | Wan 2.2-S2V 音频驱动口型（单段≈4.8s） | prompt + `reference_image` + `input_audio` | 默认 480×480/77 帧/16fps/4 步；音频时长≈frames/16（77 帧≈4.81s）；英文 wav2vec2 编码器 |
| `wan22_s2v_long` | Wan 2.2-S2V 3-chunk（≈14.9s） | prompt + `reference_image` + `input_audio` | 默认 640×640/238 帧/16fps/4 步；音频≈14.9s |
| `infinitetalk` | InfiniteTalk 单说话人口型（中文） | prompt + `reference_image` + `input_audio` | 默认 480×832/81 帧/25fps/6 步；音频≈3.24s；仅单说话人、单段 |

**H3 / HyperFlow / FastH3 参数约束**：fps 只能 24；frames = 17k+5，124–362（124≈5.17s，243≈10.13s，362≈15.08s）；宽高向上取 32 倍数，最大边 1344、总像素 ≤ 1344×768；默认 960×544。`duration_seconds` 自动吸附最近合法帧数。
**通用参数**：`seed`（省略随机）、`steps`、`audio`（H3 系默认 true）、`wait_seconds`（默认 30，最多 120）、`output_name`、`output_dir`（默认用插件配置 `outputDir`，未配置时为 `~/Videos/DSH-Video-Studio`；项目内产物用项目 `shots/ enhanced/ audio/` 等目录）。

## 选型建议（追求最好质量 + 双档）

- **终稿画面**：
  - 纯文生视频 → `comfy_video_generate` 指定 `model:"minimax_h3"`（20 步原版），1344×768；或 `comfy_video_workflow` 的 `h3_i2v/h3_flf/h3_ref2v`。
  - 有参考图/角色一致性 → `h3_ref2v`（20 步、`ref_image_size:max` 可选）；关键句复核可用 `fast` 的 `fasth3_r2v` 预演。
  - 需要快、8 步即可接近原版 → `hyperflow_*` 8 步或 `fasth3_r2v`。
  - 多镜头片子逐镜生成，镜头间用剪硬切或 AE 转场；单镜头 5–10 秒，最多 15 秒。
- **草稿档**：`hyperflow_*` 4 步、`comfy_video_generate` 选 `fast_h3_v2`/`ltx25`、或在 736×416 下预演。
- **关键帧/海报**：`ideogram_t2i`（支持中文/英文字排版）→ 存到项目 `keyframes/`，再作为 `first_frame` 或参考图。
- **超分**：终稿用 `seedvr2_upscale`（3b 快、7b 质量优先）；1080p/4K 交付前按目标画幅用 ffmpeg Lanczos 缩放/裁切；**长片段务必保持时序分块**（模板已内置）。`relayvsr_upscale` 虽快，但本机实测画面发灰、低对比、有伪影，**禁止用于终稿**；没有种子超分需求时宁可回退 raw + Lanczos。
- **流畅度**：`rife_interpolate` 2× 用于 24→48 / 25→50（已验证）；60fps 需先重定时到 30fps 再 ×2（本机未系统验证，先小样测试，勿用 ffmpeg minterpolate 做正式成片）。
- **配乐/音效**：`ace_step_music`（BGM）；H3 系列自带原生音效/对白；配音与字幕见 `video_tts`/`video_asr` 工具（VoxCPM2 + Qwen3-ASR 等，独立 venv）。
- **音频驱动口型**：`video_tts` 生成对白（或上传自己的录音）→ 用 ffmpeg 把音频裁/补到目标时长（S2V 单段 77 帧÷16=4.8125s；S2V 长段≈14.9s；InfiniteTalk 81 帧÷25=3.24s）→ `comfy_video_workflow` 对应模板，`reference_image`=人物图、`input_audio`=wav。S2V 用英文 wav2vec2（中文口型未验证）；InfiniteTalk 用中文 wav2vec2（单说话人；更长/双人需后续扩展）。
- **音频保留**：SeedVR2 / RIFE / RelayVSR 模板默认 `keep_audio:true`，从输入视频原样带回音轨。

## 提示词要点

- 画面提示词英文更稳：主体 + 动作 + 镜头运动（slow push-in / tracking / static）+ 光线 + 风格；竖屏补 `front-lit face, visible facial detail`。
- H3/FastH3/HyperFlow 可加 `Audio: 环境声/对白/音效/配乐`；对白用引号写台词。
- Ref2VA / OmniRef 提示词：用 `<Picture 1>`、`<Picture 2>` 指代参考图（人物/场景/风格），写清要保留的特征与动作。
- 首尾帧：提示词描述从第一帧到最后一帧之间发生什么，保持同一镜头与风格。
- 负面词只对 LTX / Hunyuan / Wan / VACE 生效；H3 忽略。
- 音乐：`prompt` 写风格/乐器/氛围/节奏（可中文），`lyrics` 写歌词（含 [Verse]/[Chorus] 段标），`duration_seconds` 控制时长。

## 16GB 显存与性能实测（本机）

- HyperFlow T2V 4 步：736×416 / 124 帧 / 24fps → ≈27 秒（带音轨）。
- HyperFlow I2V / FLF / R2V（4 步）：736×416 / 124 帧 → ≈29–33 秒（带音轨）；FastH3 OmniRef R2V 8 步 → ≈34 秒。
- MiniMax H3 20 步原版：1344×768 / 124 帧 ≈ 8–10 分钟/镜（更早实测）；960×544 约 2.5–4 分钟。
- FastH3 V2 8 步：1344×768 / 124 帧 ≈ 75–140 秒。
- LTX-2.5：960×544 / 97 帧 ≈ 30–54 秒。
- SeedVR2 2×：2 秒/48 帧 736×416 → 1472×832：3B ≈46 秒，7B ≈51 秒（均带音轨）；更大/更长镜头会明显更慢。
- RelayVSR 2×：2 秒/48 帧 → 1472×832 ≈3.7 秒（带音轨）。
- RIFE 124→247 帧 ≈ 4–13 秒（带音轨）。
- Wan 2.2-S2V：单段 480×480/77 帧/4 步 ≈36–50 秒；长段 3-chunk 640×640/238 帧 ≈202 秒。
- InfiniteTalk 单说话人 480×832/81 帧/6 步 ≈124 秒。
- 一次只跑一个重任务（插件自动加 GPU 锁）；OOM 时先降宽高/帧数或换 fast/ltx。
- 模型安装状态：`comfy_video_models`（T2V 三模型）；额外模型 SeedVR2 7B / Wan2.2-S2V / InfiniteTalk 已装好并被模板引用（缺失时对应模板会报模型不存在）。

## 3D 建模（ComfyUI 内置 3D 节点）

模型都在 ComfyUI 的 `models` 目录（由插件配置 `comfyDir` 或环境变量 `DSH_COMFY_DIR` 决定），无需额外 custom node：

- **Pixal3D**（单图→PBR 网格，首选）：`diffusion_models/pixal3d_int8_convrot.safetensors`；多视图另需 `pixal3d_multiview_int8_convrot.safetensors`。与 TRELLIS.2 共用 shape/texture VAE、`clip_vision/dino_v3_L_naf_fp32.safetensors`、`geometry_estimation/moge_2_vitl_normal_fp16.safetensors`、`background_removal/birefnet.safetensors`。本机 1024² 红狐摆件实测 **65.3s → 44MB GLB（4K PBR 贴图）**，VRAM 观测约 13.8GB。
- **TRELLIS.2**（PBR 备选）：`diffusion_models/trellis_2_int8_convrot.safetensors`；与 Pixal3D 共用上述文件。实测 **80.3s → 52MB GLB**，VRAM 约 14.8GB。
- **Hunyuan3D 2.1**（快速白模）：`checkpoints/hunyuan_3d_v2.1.safetensors`；实测 **35.1s**，输出**无贴图白模**（ComfyUI 版只有几何，没有 paint）。
- **TripoSplat**（快速 3DGS + 网格，风格化物体好）：`diffusion_models/triposplat_fp16.safetensors`、`vae/triposplat_vae_decoder_fp16.safetensors`、`vae/flux2-vae.safetensors`、`clip_vision/dino_v3_vit_h.safetensors`、`background_removal/birefnet.safetensors`；实测 **25.1s → SPZ + 网格 GLB**。
- **Direct3D-V3**（粗网格→细节精修，白模）：三阶段 `diffusion_models/direct3d_v3_{512,1024,1536}_int8_convrot.safetensors` + `clip_vision/dino_v3_vit_h_bf16.safetensors` + `background_removal/birefnet_v2_dis5k_bf16.safetensors`；实测三阶段 **95.4s**（512 单阶段可更快）。
- 已有：Hunyuan3D 2.0（`checkpoints/hunyuan3d-dit-v2_fp16.safetensors`、`hunyuan3d-dit-v2-mv-turbo_fp16.safetensors`）；MoGe 2 可做单图深度/点云→网格。

**用法（推荐，DSH 工具直接调用）**：
```jsonc
comfy_video_workflow { "template": "pixal3d", "image": "C:\\work\\keyframe.png", "output_dir": "C:\\work\\project\\3d", "output_name": "hero_fox" }
comfy_video_workflow { "template": "hunyuan3d_2_1", "image": "...png", "output_name": "fox_shape" }
comfy_video_workflow { "template": "triposplat", "image": "...png", "num_gaussians": 262144, "export_mesh": true }
comfy_video_workflow { "template": "direct3d_v3", "mesh": "coarse.glb", "front_image": "front.png" }
```
输出 `output_path` 是主文件（GLB/SPZ）；TripoSplat 若同时导出 SPZ+GLB，`output_path` 是网格 GLB，`output_files` 列出全部文件。3D 模板不需要 `prompt`。ComfyUI 左侧 Template Library 同样有图形界面模板（“Pixal3D & TRELLIS.2: Image to Model”等）。Pixal3D 多视图模型已安装，但尚未注册为 `comfy_video_workflow` 模板；需要时可用 ComfyUI 的 “Pixal3D: Multi Views to 3D” 模板。

**16GB 显存提示**：Pixal3D/TRELLIS.2 运行时显存接近上限（14–15GB），先关闭其它 GPU 任务；Hunyuan3D 2.1 / TripoSplat / Direct3D 11–12.4GB 可跑。完整报告见插件 `docs/3D_MODELS.md` 或项目 `report.md`。

## 常见问题

- 任务卡在 `queued`：可能前面还有任务；`comfy_video_status` 看队列；继续 `comfy_video_wait`。
- 服务重启/不可达：非终态任务会被标记失败并提示重新提交；不要盲目重复提交仍在运行的 job。
- `model_downloading`：说明还没提交成功，不要 wait 这个 job_id；反复调 `comfy_video_install_model` 直到 ready 后重新提交。
- 输出文件统一在 `output_path`；项目目录里的中间产物用 `output_dir` 写入；交付成片用 `video_project deliver` 复制到成片目录。
- 许可：H3 系（社区许可，中国境内年收入<$20M 可依条款）、LTX（< $10M）、Hunyuan（排除地区）、Ideogram（非商用）；本项目仅个人学习使用。
