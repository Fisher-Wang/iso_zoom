#!/usr/bin/env bash
set -euo pipefail

ENGINE_DIR="${1:-$HOME/Library/Application Support/IsoZoom/local_engine}"
MODELS_DIR="$ENGINE_DIR/models"
VENV_DIR="$ENGINE_DIR/.venv"
STAMP_FILE="$ENGINE_DIR/.ready_v2"
QWEN_MODEL="${ISOZOOM_QWEN_MODEL:-mlx-community/Qwen3-ASR-1.7B-8bit}"

mkdir -p "$ENGINE_DIR" "$MODELS_DIR"

# Locate `uv` across standard Homebrew & user paths (GUI apps have minimal PATH)
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin:$PATH"

UV_BIN="$(command -v uv || true)"
if [[ -z "$UV_BIN" ]]; then
  if command -v brew >/dev/null 2>&1; then
    echo "PROGRESS:正在通过 Homebrew 自动安装 uv 环境管理器..."
    HOMEBREW_NO_AUTO_UPDATE=1 brew install uv >&2
    UV_BIN="$(command -v uv || true)"
  fi
fi

if [[ -z "$UV_BIN" ]]; then
  echo "ERROR:未找到 uv，请运行: brew install uv" >&2
  exit 1
fi

# Fast path if already bootstrapped and verified
if [[ -f "$STAMP_FILE" && -x "$VENV_DIR/bin/python" && \
      -f "$MODELS_DIR/sherpa-onnx-pyannote-segmentation-3-0/model.onnx" && \
      -f "$MODELS_DIR/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx" ]]; then
  echo "READY:$VENV_DIR/bin/python"
  exit 0
fi

echo "PROGRESS:[1/3] 正在配置独立 Python 推理环境 (MLX + sherpa-onnx)..."
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  "$UV_BIN" venv --python 3.12 "$VENV_DIR" >&2
fi
"$UV_BIN" pip install --python "$VENV_DIR/bin/python" --quiet \
  sherpa-onnx soundfile numpy mlx-audio >&2

echo "PROGRESS:[2/3] 正在下载本地声纹分离与说话人识别模型 (38 MB)..."
cd "$MODELS_DIR"
if [[ ! -f "sherpa-onnx-pyannote-segmentation-3-0/model.onnx" ]]; then
  curl -fsSL "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2" | tar xjf -
fi
if [[ ! -f "3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx" ]]; then
  curl -fsSLO "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx"
fi

echo "PROGRESS:[3/3] 正在预热本地语音识别模型 ($QWEN_MODEL)..."
"$VENV_DIR/bin/python" - "$QWEN_MODEL" <<'PY' >&2
import sys
from huggingface_hub import snapshot_download
snapshot_download(repo_id=sys.argv[1])
PY

date -u +"%Y-%m-%dT%H:%M:%SZ" > "$STAMP_FILE"
echo "READY:$VENV_DIR/bin/python"
