# RealTimeNote

面向 Apple Silicon 的原生 macOS 本地低延迟语音转写与 AI 实时整理、撰稿工作台。

## 核心特性

- **实时双音源 + 离线音视频导入**
  - 原生 `AVAudioEngine` 麦克风采集 + `ScreenCaptureKit` 系统音频内录（免虚拟声卡抓取会议、发布会与直播），支持单路或混合录制。
  - 零 FFmpeg 依赖导入本地音视频文件（`.m4a` / `.mp3` / `.wav` / `.flac` / `.mp4` / `.mov`），并支持点击任意时间戳精准回听。
- **双本地低延迟语音识别引擎**
  - **系统原生 `SpeechAnalyzer`**（macOS 26+，ANE 加速、零模型下载、亚秒级流式输出）。
  - **开源 `WhisperKit`**（CoreML / ANE，高精度与中英混说，应用内管理模型）。
- **三层内容流水线 & 原生 macOS 26 极简界面**
  - **第 1 层（逐字原稿）**：完整时间戳留底与回听，支持一键跳转核对原话。
  - **第 2 层（实时整理笔记）**：主阅读画布，自动过滤寒暄、口水词与重复铺垫，提供「精简可读」与「保真圆润」两档风格，支持全局 + 会话级专有名词热词表，以及零额外调用的实时重点语句高亮（标黄 / 标红 / 双色分级 + 3B–4B 规则兜底）。
  - **第 3 层（多模式智能文稿）**：原生右侧 Inspector 支持基于同一份整理素材随时切换生成「会议纪要（动态 5 板块增量合并与强模型归并）」「新闻通稿」「深度总结」「完整润色稿」「采访实录」「自定义模板」，并支持独立导出无时间戳纯净整理稿。
- **接续补录模式（Continuation / Catch-Up）**
  - 支持在实时记录过程中，后台低优先级补录一个或多个前置录音文件，自动拼接统一时间轴、衔接去重并提炼前情摘要回填至实时上下文。
- **三后端 × 双独立模型配置**
  - 「实时整理模型」与「深度撰稿模型」可分别独立配置为 **Antigravity (`agy` CLI)**、**自定义本地模型路径**（`.gguf` 托管 `llama-server` / MLX 目录托管 `mlx_lm.server`），或 **本地 OpenAI 兼容服务**（LM Studio / Ollama 等）。

## 系统要求

- **硬件**：Apple Silicon Mac（M1–M5）
- **系统**：macOS 15.0+（推荐使用 **macOS 26+** 以启用原生 `SpeechAnalyzer` 与 Liquid Glass 原生外观）

## 安装与首次打开

1. 从 [Releases](https://github.com/himiloma/real-time-note/releases) 下载 `RealTimeNote-v1.0.0-arm64.dmg`（或 `.zip`），将 `RealTimeNote.app` 拖入 `/Applications`。
2. **首次打开提示（Ad-hoc 本地签名说明）**：当前发布包尚未经过 Apple Developer ID 公证。如 macOS 提示“无法验证开发者”或“已损坏”，请任选以下一种方式放行（仅需首次操作一次）：
   - **终端一行解除隔离**：
     ```bash
     xattr -cr /Applications/RealTimeNote.app
     ```
   - 或打开「系统设置 → 隐私与安全性」，在页面底部点击 **「仍要打开」**。
3. **系统权限**：首次开始记录时请允许「麦克风」与「语音识别」权限；如需内录会议/直播系统声音，请在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中勾选 `RealTimeNote` 后重启应用。

## 从源码构建

```bash
git clone https://github.com/himiloma/real-time-note.git
cd real-time-note
swift test
bash scripts/build_app.sh
open build/RealTimeNote.app
```

生成分发包（`.dmg` + `.zip` + `SHA256SUMS.txt`）：

```bash
bash scripts/package_release.sh 1.0.0
```

## 隐私与本地数据

所有会话记录、实时录音与偏好设置默认仅保存在本机：
- 会话与录音：`~/Library/Application Support/RealTimeNote/`
- 偏好设置：`~/Library/Preferences/com.miloma.RealTimeNote.plist`

## 开源致谢

- [WhisperKit](https://github.com/argmaxinc/WhisperKit) (Argmax, Inc.)
- [swift-transformers](https://github.com/huggingface/swift-transformers) (Hugging Face)
- [swift-crypto](https://github.com/apple/swift-crypto) · [swift-collections](https://github.com/apple/swift-collections)

## License

MIT License — 详见 [LICENSE](LICENSE)。
