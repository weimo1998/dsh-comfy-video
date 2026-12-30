# dsh-comfy-video — 本地 AI 视频生产线（DSH 插件）

把本机 **ComfyUI** 的视频 / 图像 / 音频 / 3D 生成能力、外部创意软件和本地 TTS/ASR 组织成一条可被 **DeepSeek Harness（DSH）** Agent 与侧边栏面板统一调度的视频生产线：从成片规格确认、剧本与关键帧、镜头生成、3D 资产、剪辑合成，到审片、RIFE 流畅版、交付与验收。

> 插件**不捆绑** ComfyUI、模型权重、Python 环境、ffmpeg 或 Adobe/剪映/C4D/Blender/UE 安装包；它负责编排你本机已安装的环境。

## 功能

- **24 个 ComfyUI 工作流模板**（`comfy_video_workflow` / `comfy_video_templates`）
  - 视频：`h3_i2v` / `h3_flf` / `h3_ref2v`、`hyperflow_t2v` / `hyperflow_i2v` / `hyperflow_flf` / `hyperflow_r2v`、`fasth3_r2v`、`hunyuan15_t2v`、`wan22_5b_i2v`、`vace_v2v`、`wan22_s2v` / `wan22_s2v_long`、`infinitetalk`
  - 图像 / 音乐：`ideogram_t2i`、`ace_step_music`
  - 增强：`seedvr2_upscale`、`rife_interpolate`、`relayvsr_upscale`（仅快速预览）
  - 3D 建模（输出 GLB/SPZ）：`pixal3d`（PBR 首选）、`trellis2`（PBR）、`hunyuan3d_2_1`（白模）、`triposplat`（3DGS + 网格）、`direct3d_v3`（网格精修）
- **文生视频工具**：`comfy_video_generate`（`minimax_h3` / `fast_h3_v2` / `ltx25`，自动选型与模型下载）、`comfy_video_wait` / `comfy_video_status` / `comfy_video_cancel` / `comfy_video_models` / `comfy_video_install_model`
- **配音与字幕**：`video_tts`（VoxCPM2 / dots.tts-soar / Edge TTS）、`video_asr`（Qwen3-ASR + ForcedAligner → JSON / SRT）
- **外部软件适配**（按需启用）：`premiere_run`、`ae_run`、`ps_run`、`blender_run`、`c4d_run`、`ue_run`、`jianying_run`
- **项目管理**：`video_project`（标准项目目录、阶段、审片门 `pending/approved/rejected/skipped`、交付记录）
- **审片面板**：DSH 侧边栏「视频生产线」主面板 + 会话内进度条；支持发起成片、取消任务、项目列表、分镜 / 终剪审片（含跳过）、结果细节确认状态、成片预览与打开目录
- **导演级技能 `video-production`**：自动 `/grilling` 结果细节确认（制作前 + 交付前）、双档（草稿 / 终稿）、审片门、验收自检与降级规则；配套 `comfyui-video` 技能
- **GPU 串行锁**：ComfyUI 生成 / 增强、外部软件重动作、TTS 推理同一时间只跑一个

## 环境要求

| 依赖 | 说明 |
|---|---|
| DeepSeek Harness | `^0.4.0-rc.1`（在 0.4.0-rc.2 上验证） |
| Node.js | `>=20`（插件服务端只使用 Node 内置模块；无需 `npm install`） |
| ComfyUI | 建议 0.50 或更新版本，已安装所需模型与 3D 节点；默认地址 `http://127.0.0.1:8188` |
| ffmpeg / ffprobe | 成片补齐、封装与部分适配器需要；需在 PATH 中可用 |
| 可选：外部软件 | Premiere Pro 2026、After Effects 2026、Photoshop 2026、剪映专业版 12.1、Cinema 4D 2025、Blender 5.0、Unreal Engine 5.9（各自需合法授权与已安装的版本；本插件不绕过任何许可 / 登录） |
| 可选：TTS / ASR | 两个独立 Python 虚拟环境（VoxCPM2、dots.tts-soar、Qwen3-ASR + ForcedAligner 等模型不随插件分发） |

> 当前主要面向 **Windows 10/11** 测试与使用：外部软件适配器使用 PowerShell / Adobe COM / CEP。ComfyUI 与 Node 核心逻辑在其他系统上理论上可用，但未做完整验证。

## 安装与启用

发布到插件市场后，在 DSH 的插件市场 / 插件管理中添加索引并安装 `dsh-comfy-video`；也可以从本地 tarball 或解压目录安装。安装后启用插件并刷新页面，左侧边栏出现「视频生产线」面板。

首次使用前，请确认 ComfyUI 与本机路径配置正确（见下节），然后在新会话中加载 `video-production` 技能，或直接在面板点击「发起成片」。插件会先自动进入 **制作前 `/grilling` 结果细节确认**，确认后才开始分镜与生成。

## 配置

发布包不包含任何开发机路径。默认配置见 `lib/paths.js` 与 `lib/comfy-client.js`；可在插件配置中覆盖，或设置环境变量后重启 DSH（推荐环境变量，简单且不会写死路径）。

### 环境变量

| 变量 | 作用 | 未设置时的默认值 |
|---|---|---|
| `DSH_COMFY_DIR` | ComfyUI 安装目录 | Windows `C:/ComfyUI`；其他系统 `~/ComfyUI` |
| `DSH_PYTHON` 或 `COMFYUI_PYTHON` | ComfyUI 使用的 Python 解释器 | Windows `python`；其他系统 `python3` |
| `DSH_VIDEO_OUTPUT_DIR` | 成片 / 模型默认输出根目录 | `~/Videos/DSH-Video-Studio` |
| `DSH_VIDEO_PROJECTS_ROOT` | 项目目录 | `<DSH_VIDEO_OUTPUT_DIR>/projects` |
| `DSH_GPU_LOCK_DIR` 或 `VIDEO_GPU_LOCK` | GPU 串行锁目录 | 系统临时目录下 `dsh-video-production-gpu.lock` |
| `DSH_TTS_PYTHON` / `DSH_ASR_PYTHON` | TTS / ASR 虚拟环境的 Python | 回退到 `DSH_PYTHON` 或系统 `python` |
| `DSH_TTS_MODEL_ROOT` / `DSH_ASR_MODEL_ROOT` | TTS / ASR 模型目录 | `<outputDir>/models/tts` |
| `DSH_BLENDER_EXE` | Blender 可执行文件 | PATH 中的 `blender` 或标准安装目录 |
| `DSH_UE_ROOT` | Unreal Engine 根目录 | `C:\Program Files\Epic Games\UE_5.9`（或 `UE_5.8`） |
| `DSH_C4D_HOME` | Cinema 4D 安装目录 | `C:\Program Files\Maxon Cinema 4D 2026/2025/2024` 自动搜索 |
| `JY_PYTHON` | 剪映适配器 Python | PATH 中的 `python` |
| `JY_INSTALL_DIR` / `JY_DRAFT_ROOT` | 剪映安装 / 草稿目录 | `%LOCALAPPDATA%\JianyingPro\Apps`、`Documents\JianyingPro Drafts` |

### 插件配置字段

`comfyDir`、`pythonExe`、`host`、`port`、`outputDir`、`autoStart`、`autoDownload`、`enableManager`、`startTimeoutMs`、`projectsRoot`、`gpuLockDir`、`ttsPython`、`asrPython`、`ttsModelRoot`、`asrModelRoot`。

> `pythonExe` 必须指向**带 ComfyUI 依赖的 Python**（或一个已激活的环境），插件用 `python <comfyDir>/main.py ...` 自动启动 ComfyUI。`autoDownload` 会尝试从 Hugging Face / 镜像下载缺失的文生视频模型；所有模型仍受各自许可约束。
>
> Adobe 适配器会探测标准安装目录；如安装位置特殊，请通过对应工具参数（如 `project` / `psd` / 输入脚本路径等）或适配器支持的环境变量指定。安装 Premiere 隐藏 CEP 桥可先调用 `premiere_run action="install_bridge"`。

## 快速开始

1. **准备 ComfyUI**：启动 ComfyUI 或让插件自动启动；先调用 `comfy_video_templates` 查看 24 个模板的素材要求与参数约束。
2. **检查面板**：打开左侧「视频生产线」，确认 ComfyUI 状态为运行中、GPU 锁空闲。
3. **发起成片**：在面板填写项目名与 brief，或直接对 Agent 说“用视频生产线做一条成片”。Agent 会：
   - 自动 `/grilling` 确认成片规格与交付物 → 写入项目 `review/result_details.md`
   - 写剧本 / 分镜 / 关键帧 → 生成联系表 JPG → `storyboard` 审片（或按用户要求标记 `skipped`）
   - 生成镜头 / 配乐 / 3D 资产 / 包装 → 剪辑与粗剪预览
   - 终剪审片 → 交付前再次 `/grilling` 确认实际结果 → 母版导出 → `video_project action="deliver"`
4. **交付**：`deliver` 会把成片复制到成片目录并登记在项目 `project.json`；项目目录保留脚本、关键帧、镜头、工程文件与日志，便于回溯。

### 模板示例

```jsonc
// 快速文生视频
comfy_video_workflow { "template": "hyperflow_t2v", "prompt": "Slow push-in on a glowing nebula...", "frames": 124, "output_name": "nebula" }

// 单图生 3D（PBR）
comfy_video_workflow { "template": "pixal3d", "image": "C:\\work\\keyframe.png", "output_dir": "C:\\work\\project\\3d", "output_name": "hero" }

// 超分 / 插帧（需要输入视频）
comfy_video_workflow { "template": "seedvr2_upscale", "video": "C:\\work\\rough.mp4", "multiplier": 2 }
comfy_video_workflow { "template": "rife_interpolate", "video": "C:\\work\\rough.mp4", "fps": 50 }
```

3D 模板不需要 `prompt`：图片模板用 `image`；`direct3d_v3` 用 `mesh`（GLB/GLTF/OBJ/STL）+ `front_image`。模型文件与节点缺失时，请按 ComfyUI 错误日志补齐对应权重或更新 ComfyUI。

## 外部软件适配器（可选）

| 工具 | 软件 | 常用动作 |
|---|---|---|
| `premiere_run` | Premiere Pro 2026 | `probe`、`install_bridge`、`start/status/stop`、`run_script`、`smoke_edit`、`render` |
| `ae_run` | After Effects 2026 | `probe`、`run_script`、`render` |
| `ps_run` | Photoshop 2026 | `probe`、`run_script`、`render_psd` |
| `blender_run` | Blender 5.0 | `probe`、`run_script`、`render_scene` |
| `c4d_run` | Cinema 4D 2025 | `probe`、`run_script`、`render_scene` |
| `ue_run` | Unreal Engine 5.9 | `probe`、`run_script`、`render_mrq` |
| `jianying_run` | 剪映专业版 12.1 | `probe`、`projects`、`state`、`open_project`、`export`、`launch_export`、`new_draft`、`draft_*` |

首次使用某软件前先 `probe`；各工具的参数 schema 与 `help` 动作会列出可用键。软件未安装、未登录、被许可弹窗阻塞或版本不匹配时，适配器会如实返回错误，不会绕过授权；可在制作流程中降级到其他软件或 ffmpeg。

## 声音与字幕

- `video_tts`：默认 `voxcpm`（本地 VoxCPM2）；`dots`（本地 dots.tts-soar）；`edge`（微软在线语音，草稿 / 兜底，文本会发送到在线服务）。
- `video_asr`：本地 Qwen3-ASR-1.7B + ForcedAligner，输出 JSON 或 SRT；提供 `script` 时只做强制对齐。
- TTS / ASR 需要自行准备 Python 虚拟环境与模型；未配置时对应工具会返回明确的缺失提示，不影响 ComfyUI 视频流程。
- 字幕默认只交付 SRT、不烧录；需要烧录时在 Premiere / AE / 剪映中制作。

## 隐私与网络

- 生成、3D、TTS（voxcpm/dots）、ASR 与外部软件操作均在本机执行；插件不发送遥测。
- 联网仅发生在：下载模型（Hugging Face / 配置的镜像）、Edge TTS 合成、以及你主动在外部软件中发起的操作。
- 项目文件、关键帧、镜头与日志保存在本机项目目录；请在交付前检查是否包含敏感信息。

## 已知限制

- 模型权重与第三方软件不随包分发；请自行确认并遵守 ComfyUI、模型（H3、LTX、Hunyuan、Ideogram 非商用等）、Adobe、剪映、Maxon、Epic、Blender 的许可。
- 3D 模板在 16GB 显存上已验证：Pixal3D/TRELLIS.2 占用约 14–15GB，建议先释放其他 GPU 占用；Hunyuan3D 2.1 / TripoSplat / Direct3D-V3 约 11–12GB。
- `relayvsr_upscale` 仅快速预览，输出可能发灰、低对比或出现伪影；终稿请用 `seedvr2_upscale`。
- H3 / HyperFlow / FastH3 的 fps 固定 24、帧数为 `17k+5`（124–362）；长镜头需拆段。H3 原生音轨与 TTS 对白同时存在时需在剪辑阶段替换或压低原声。
- 测试主要在 Windows、DSH 0.4.0-rc.2、ComfyUI 0.50 环境下完成；其他版本或系统可能需要调整路径、节点或模型。
- 自动 `/grilling`、审片门与交付确认是流程约定，由 Agent 与技能执行；插件会记录状态并展示在面板，但不会替代你对成片的最终确认。

## 开发与验证

```powershell
node test/unit.mjs        # 工具注册、参数解析与工作流构建自检
node test/smoke.mjs overview   # 需本机 ComfyUI 运行
```

## 许可

插件代码以 [MIT](LICENSE) 许可发布。第三方模型、工作流模板源与外部软件各自保留其原许可；使用前请自行核对。本插件仅供学习与个人创作使用，商用前请确认所有依赖与素材的授权。
