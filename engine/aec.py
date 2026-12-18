"""録画のあとでマイクの音からエコー（スピーカーから回り込んだ相手の声）を消す。

相手の声（OBS の 2 本目）をお手本にして、マイク（3 本目）から同じ形の成分を引く。
処理は WebRTC のエコーキャンセル（AEC3）で、LiveKit の Python パッケージに入っているものを使う。
会議アプリ（Meet・Zoom・Discord）が通話の中でやっている処理を、録画したファイルに後からかける形。

単体でも動く:  uv run python aec.py <マイク.wav> <相手.wav> <出力.wav>
"""

from __future__ import annotations

import sys
import wave
from pathlib import Path

import numpy as np

RATE = 16000  # process.py が whisper 用に抜き出す形（16kHz モノラル）と合わせる
FRAME = RATE // 100  # WebRTC は 10ms ずつ処理する


def read_wav(path: Path) -> np.ndarray:
    with wave.open(str(path), "rb") as w:
        if w.getframerate() != RATE or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise ValueError(f"{path}: 16kHz・モノラル・16bit の wav が必要です")
        return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)


def write_wav(path: Path, data: np.ndarray) -> None:
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(data.astype(np.int16).tobytes())


def cancel_echo(mic: np.ndarray, remote: np.ndarray) -> np.ndarray:
    """mic から remote の回り込みを消した音を返す。2 本は録画の中で時刻が揃っている前提"""
    from livekit import rtc

    n = max(len(mic), len(remote))
    n += -n % FRAME
    mic = np.pad(mic, (0, n - len(mic)))
    remote = np.pad(remote, (0, n - len(remote)))
    apm = rtc.AudioProcessingModule(echo_cancellation=True, high_pass_filter=True)
    out = np.empty(n, dtype=np.int16)

    def run(i0: int, i1: int, keep: bool) -> None:
        for i in range(i0, i1, FRAME):
            ref = rtc.AudioFrame(remote[i:i + FRAME].tobytes(), RATE, 1, FRAME)
            apm.process_reverse_stream(ref)  # いまスピーカーから出た音（お手本）
            cap = rtc.AudioFrame(mic[i:i + FRAME].tobytes(), RATE, 1, FRAME)
            apm.process_stream(cap)  # その時刻にマイクが拾った音。書き換えられて返る
            if keep:
                out[i:i + FRAME] = np.frombuffer(bytes(cap.data), dtype=np.int16)

    # 通話と違って録画は全部手元にあるので、先に一度流して部屋の響きを覚えさせてから本番をかける。
    # 覚えるまでの最初の数秒にエコーが残るのを防ぐ（空回しは長くても先頭 2 分で足りる）
    run(0, min(n, RATE * 120), keep=False)
    run(0, n, keep=True)
    return out


def cancel_echo_file(mic: Path, remote: Path, out: Path) -> Path:
    write_wav(out, cancel_echo(read_wav(mic), read_wav(remote)))
    return out


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit("使い方: aec.py <マイク.wav> <相手.wav> <出力.wav>")
    cancel_echo_file(*map(Path, sys.argv[1:]))
