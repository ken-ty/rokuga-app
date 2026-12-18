#!/bin/bash
# 会議録画.app と、その依存（OBS・ffmpeg・uv）を入れる。何度実行してもよい。
#   1. Homebrew で OBS・ffmpeg・uv を入れる（Brewfile）
#   2. 会議録画.app を組み立てて ~/Applications に置く
#   3. 文字起こしの環境と whisper のモデル（約 1.6 GB）を先に用意する（初回の録画で待たないため）
# 外すときは ./uninstall.sh
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
MR_HOME="$HOME/Library/Application Support/MeetingRecorder"

if [ "$(uname -m)" != "arm64" ]; then
  echo "Apple シリコンの Mac が必要です（文字起こしに mlx を使うため）" >&2
  exit 1
fi
if ! command -v brew >/dev/null; then
  echo "Homebrew が必要です: https://brew.sh" >&2
  exit 1
fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo "アプリを組み立てるのに Xcode のコマンドラインツールが要ります: xcode-select --install" >&2
  exit 1
fi

echo "== 1/3 依存を入れます（OBS・ffmpeg・uv）"
brew bundle --no-upgrade --file="$DIR/Brewfile"  # 入っているものは上げない

echo "== 2/3 アプリを組み立てます"
"$DIR/app/build.sh"

echo "== 3/3 文字起こしの環境とモデルを用意します（初回は数分）"
mkdir -p "$MR_HOME"
ENGINE="$HOME/Applications/会議録画.app/Contents/Resources/engine"
export UV_PROJECT_ENVIRONMENT="$MR_HOME/venv" PYTHONDONTWRITEBYTECODE=1
uv sync --frozen --quiet --project "$ENGINE"
uv run --frozen --quiet --project "$ENGINE" python -c \
  "from huggingface_hub import snapshot_download; snapshot_download('mlx-community/whisper-large-v3-turbo')"

cat <<'EOF'

入りました。~/Applications/会議録画.app を開いてください（Dock に置くと便利です）。
最初の 1 回だけ、システム設定 → プライバシーとセキュリティ →「画面収録とシステムオーディオ録音」で
OBS をオンにしてください。アプリの「録る前に確かめる」で、許可・映像・音を確かめられます。
EOF
