# IsoZoom

面向 macOS (Apple Silicon / macOS 14.2+) 的极轻量 Zoom 隔离挂机录音与云端实时转写工具——**零虚拟机、零本地大模型占用**，支持同时用原生 Zoom 参加另一场会议，不干扰看视频、蓝牙耳机（AirPods）音质和语音输入法；支持无缝切换「临时偷听 / 继续静音」、**免戴耳机实时滚动会议文字流并自动保存 `.md` / `.srt` 转写稿**、智能会议结束自动停录，以及搭配 `BlackHole 2ch` 的一键「临时发言」。

## 核心能力

1. **独立隔离 Chrome 实例跑 Zoom Web Client**
   - 使用独立配置目录（`profile/`），与你日常的 Chrome 和原生 Zoom 完全解耦，可同时用原生 Zoom 参加另一场会议。
   - 自动将普通 Zoom 邀请链接（`/j/<id>?pwd=...`、完整邀请文案、会议号、`zoommtg://`）转为网页端链接（`/wc/<id>/join?...`）。
   - 未安装 `BlackHole 2ch` 时自动启用纯静音假麦克风（`assets/silence.wav`）与纯黑假摄像头（`assets/black.y4m`）；安装 `BlackHole 2ch` 后自动切换到可随时开麦模式。
2. **macOS 原生 CoreAudio Process Tap 精准静音 & 录音**
   - 仅按进程树（PID）拦截隔离 Chrome 实例的音频流，**完全不影响**日常 Chrome、原生 Zoom 或其他 App。
   - 默认静音挂机，检测到会议出声自动录成低体积 AAC 音频（`recordings/zoom_YYYY-MM-DD_HH-mm-ss.m4a`，约 28 MB/小时）。
   - 支持**无缝切换「🎧 临时偷听 / 🔇 继续静音」**，全程不中断录音。
3. **智能会议结束检测（中场闭麦不误停）**
   - 通过隔离 Chrome 本机回环 CDP（`127.0.0.1`）持续检测 Zoom 网页真实状态：中场休息全员闭麦 20 分钟也不会误停；主持人结束会议、被移出、退出会议页、关闭会议标签页或会议室从多人降到仅剩自己 1 人持续 2 分钟时，自动停止并保存录音。
   - 可选勾选「会议结束后自动关闭隔离 Chrome」释放内存，也提供可选的超长无声兜底（默认关闭）。
4. **一键「🎤 临时发言 / 🔇 结束发言回到挂机」（搭配 `BlackHole 2ch`）**
   - 安装极轻量的开源驱动 `BlackHole 2ch`（0 后台进程、0 CPU 占用）；进入 Zoom 网页版时会自动通过 WebRTC Hook 将麦克风锁定到 `BlackHole 2ch`（并隐藏 BlackHole 扬声器防回声），无需手动切换。
   - 平时挂机完全静音、绝不碰真实麦克风和 AirPods；开到一半想说话时点控制面板或顶部菜单栏的 **「🎤 临时发言」** 按钮，自动开启临时偷听 + 将真实麦克风（默认优先 MacBook 内置麦，保 AirPods 立体声音质）桥接进 `BlackHole 2ch` + 同步取消 Zoom 静音，同时把你的发言混录进 `.m4a`。说完点 **「🔇 结束发言 · 回到挂机」** 立刻释放真实麦克风、恢复静音挂机。
5. **云端实时语音转写 & 自动落盘 `.md` / `.srt`（本地 0 模型占用）**
   - 内置 **OpenAI**（`gpt-4o-mini-transcribe` / `whisper-1`）、**Groq**（`whisper-large-v3-turbo`）、**硅基流动 SiliconFlow**（`FunAudioLLM/SenseVoiceSmall`）及任意 **自定义 OpenAI 兼容接口** 一键预设（同时自动识别 `ISOZOOM_API_KEY` / `OPENAI_API_KEY` / `GROQ_API_KEY` 环境变量）。
   - **静音挂机实时文字流**：通过 16 kHz VAD 人声检测智能按语句停顿切分（全员沉默期间 0 API 请求、防静音幻觉），不用戴耳机也能在控制面板实时瞄一眼会议聊到哪；停录后自动在录音同目录保存完整带时间戳的 `.md` 与 `.srt` 字幕。
   - **长音频分片转写 & 命令行直调**：支持在面板一键转写任意历史 `.m4a`（自动按静音边界分片，数小时长会议也不会触发云端 25 MB 大小限制），或直接在终端运行 `isozoom --transcribe <录音文件.m4a>`。

## 安装（Homebrew 一键安装，推荐）

要求：macOS 14.2+（Apple Silicon），已安装 Google Chrome。

```bash
brew install --cask Fisher-Wang/tap/iso-zoom
```

> 也可以分步添加 Tap 后安装（包名 `iso-zoom`，兼容别名 `isozoom`）：
> ```bash
> brew tap Fisher-Wang/tap
> brew install --cask iso-zoom
> ```

- **可选（启用会议中途「🎤 临时发言」）**：
  ```bash
  brew install --cask blackhole-2ch
  ```
- **启动方式**：
  - 直接在「应用程序 / 启动台」双击打开 **IsoZoom.app**
  - 或在终端运行命令行（支持直接传入 Zoom 邀请链接、邀请文案或会议号）：
    ```bash
    isozoom
    isozoom "https://us06web.zoom.us/j/123456789?pwd=xxx"
    isozoom --transcribe ~/Library/Application\ Support/IsoZoom/recordings/zoom_xxx.m4a
    ```
  - 通过 Homebrew 安装时，隔离 Chrome 配置、日志与录音默认保存在 `~/Library/Application Support/IsoZoom/`（可在控制面板或菜单栏一键「打开录音文件夹」）。
- **升级与卸载**：
  ```bash
  brew upgrade --cask iso-zoom
  brew uninstall --cask iso-zoom          # 保留历史录音与登录状态
  brew uninstall --cask --zap iso-zoom    # 彻底清理应用数据与录音目录
  ```

## 从源码编译（开发者）

- 环境要求：macOS 14.2+（Apple Silicon）、Google Chrome、Xcode Command Line Tools（`swiftc`）
- 可选：`ffmpeg`（若缺少 `assets/` 静音资源时由 `build.sh` 自动生成）

### 编译并启动

```bash
./build.sh
./isozoom
```

也可以直接带上 Zoom 邀请链接或会议号启动：

```bash
./isozoom "https://us06web.zoom.us/j/123456789?pwd=xxx"
```

### 发布新版本到 Homebrew

```bash
./scripts/release.sh 1.0.1
```

该脚本会自动编译打包 `dist/IsoZoom-<version>-arm64.zip`、推送 Git tag、发布 GitHub Release，并同步更新 `Fisher-Wang/homebrew-tap` 的版本号与 SHA256。

> 双击编译生成的 `IsoZoom.app` 会立即弹出控制面板并常驻顶部菜单栏；关闭面板窗口会自动最小化到顶部菜单栏且不中断录音，再次双击 `IsoZoom.app` 或点菜单栏「打开控制面板」即可唤回。

## 首次权限说明

1. **仅系统音频录制（必需，首次出声时弹出一次）**：允许 **IsoZoom** 的「仅系统音频录制」(System Audio Recording Only)，以便静默拦截并录制隔离窗口音频。
2. **麦克风权限（仅点击「临时发言」时请求一次）**：仅在主动开启「临时发言」时临时读取真实麦克风转发到 `BlackHole 2ch`，挂机时不会访问麦克风。

## 项目结构

```text
├── build.sh                     # 编译、签名并原子生成 IsoZoom.app
├── isozoom                      # CLI 启动脚本（支持直接传 Zoom 链接）
├── assets/                      # 静音假麦（silence.wav）与纯黑假摄像头（black.y4m）
└── Sources/
    ├── main.swift               # 应用入口、单实例与版本升级接管
    ├── ChromeManager.swift      # 隔离 Chrome 启动、CDP 端口管理与进程树追踪
    ├── ZoomURLConverter.swift   # Zoom 邀请链接 / 文案 / 会议号 -> Web Client URL
    ├── ZoomMeetingMonitor.swift # 本机 CDP 智能会议结束检测、静音同步与 BlackHole 自动锁麦
    ├── TranscriptionEngine.swift# 云端实时 VAD 分段转写、长音频分片转写与 .md/.srt 落盘
    ├── MicBridgeEngine.swift    # CoreAudio HAL 真实麦克风 -> BlackHole 2ch 低延迟桥接
    ├── AudioTapEngine.swift     # CoreAudio Process Tap 静音/偷听、混录与 AAC .m4a 落盘
    ├── ControlPanel.swift       # SwiftUI 原生控制面板
    └── MenuBarController.swift  # 顶部菜单栏图标与菜单控制
```

运行日志位于 `profile/isozoom.log`（已被 `.gitignore` 忽略）。
