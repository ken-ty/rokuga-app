#!/bin/bash
# 会議録画.app を外す。保存先に置いた録画は消さない。
#   ./uninstall.sh          アプリだけ外す（処理待ちの録画・文字起こしの環境は残す）
#   ./uninstall.sh --all    アプリ専用のフォルダ（処理待ちの録画・環境・ログ）も消す
# OBS・ffmpeg・uv は他でも使うので残す（要らなければ brew uninstall）。
# OBS の「会議録画」プロファイルとシーンは、OBS の画面から消せる。
set -u
rm -rf "$HOME/Applications/会議録画.app"
defaults delete io.github.ken-ty.meeting-recorder 2>/dev/null
if [ "${1:-}" = "--all" ]; then
  rm -rf "$HOME/Library/Application Support/MeetingRecorder"
  echo "アプリと、アプリ専用のフォルダを消しました"
else
  echo "アプリを外しました（処理待ちの録画は ~/Library/Application Support/MeetingRecorder/raw に残っています）"
fi
