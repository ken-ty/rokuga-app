"""OBS が書いた生の録画を文字起こしして、保存先へ移す。会議録画.app が録画を止めたあとに呼ぶ。

  process.py --out <保存先フォルダ>

生の録画はアプリ専用の場所（~/Library/Application Support/MeetingRecorder/raw）に置かれている。
録画中のファイル（最終更新が新しい・OBS が開いている）には触らない。
会議名とモードは録画と同じ名前の .json（{"title": ..., "mode": "screen|camera|audio"}）から読む。アプリが録画中に書く。
音声だけ（mode が audio）の録画は、黒い映像を捨てて .m4a で置く。
スマホなどから取り込んだ動画（source が import）も同じ raw に入る（会議録画.app がコピーする）。
画質は変えずにそのまま保存先へ移す。音声は 1 本として扱い、話者は分けない。
失敗した録画は raw に残し、同名の .failed に理由を書く（アプリから再試行できる）。
"""

from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import time
from difflib import SequenceMatcher
from pathlib import Path

import aec  # 同じフォルダの aec.py

HOME = Path(os.environ.get("MR_HOME", Path.home() / "Library/Application Support/MeetingRecorder"))
RAW = HOME / "raw"
WORK = HOME / "work"
MODEL = "mlx-community/whisper-large-v3-turbo"
QUIET_SECONDS = 5  # 最終更新からこれだけ経ったファイルだけ扱う（OBS が書き終えたもの）
NAME_RE = re.compile(r"(\d{4})-(\d{2})-(\d{2}) (\d{2})-(\d{2})-(\d{2})")
DEFAULT_TITLE = "会議"
# 扱う動画・音声。会議録画.app（importer.swift の mediaExtensions）と合わせる
MEDIA = {".mp4", ".mov", ".m4v", ".mkv", ".m4a", ".mp3", ".wav", ".aac", ".caf", ".aiff", ".aif"}


def tool(name: str) -> str:
    path = shutil.which(name) or next(
        (p for p in (f"/opt/homebrew/bin/{name}", f"/usr/local/bin/{name}") if Path(p).exists()), None)
    if not path:
        raise RuntimeError(f"{name} が見つかりません（brew install {name}）")
    return path


def log(msg: str) -> None:
    print(f"{dt.datetime.now().astimezone():%Y-%m-%d %H:%M:%S} {msg}", flush=True)


def notify(title: str, body: str) -> None:
    script = f"display notification {json.dumps(body, ensure_ascii=False)} with title {json.dumps(title, ensure_ascii=False)}"
    subprocess.run(["/usr/bin/osascript", "-e", script], check=False)


def in_use(path: Path) -> bool:
    if time.time() - path.stat().st_mtime < QUIET_SECONDS:
        return True
    r = subprocess.run(["/usr/sbin/lsof", "-t", str(path)], capture_output=True, text=True)
    return bool(r.stdout.strip())


def duration_seconds(path: Path) -> float:
    r = subprocess.run(
        [tool("ffprobe"), "-v", "error", "-show_entries", "format=duration", "-of", "json", str(path)],
        capture_output=True, text=True, check=True,
    )
    return float(json.loads(r.stdout)["format"]["duration"])


def started_at(path: Path) -> dt.datetime:
    m = NAME_RE.search(path.stem)
    if m:
        return dt.datetime(*map(int, m.groups())).astimezone()
    return dt.datetime.fromtimestamp(path.stat().st_birthtime).astimezone()


def meta_of(video: Path) -> dict:
    try:
        return json.loads(video.with_suffix(".json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def safe(name: str) -> str:
    name = re.sub(r'[\\/:*?"<>|\n\r\t]', " ", name).strip()
    return re.sub(r"\s+", " ", name)[:80] or DEFAULT_TITLE


def hms(sec: float) -> str:
    sec = int(sec)
    return f"{sec // 3600:02d}:{sec % 3600 // 60:02d}:{sec % 60:02d}"


def srt_time(sec: float) -> str:
    ms = int(round(sec * 1000))
    return f"{ms // 3600000:02d}:{ms % 3600000 // 60000:02d}:{ms % 60000 // 1000:02d},{ms % 1000:03d}"


def audio_stream_count(path: Path) -> int:
    r = subprocess.run(
        [tool("ffprobe"), "-v", "error", "-select_streams", "a", "-show_entries", "stream=index", "-of", "csv=p=0", str(path)],
        capture_output=True, text=True, check=True,
    )
    return len(r.stdout.split())


def whisper(path: Path) -> list[dict]:
    import mlx_whisper

    result = mlx_whisper.transcribe(
        str(path), path_or_hf_repo=MODEL, language="ja",
        condition_on_previous_text=False,
        # 無音の区間に「ご視聴ありがとうございました」等が湧くのを抑える
        word_timestamps=True, hallucination_silence_threshold=2.0,
    )
    return [s for s in result["segments"] if s["text"].strip() and s.get("no_speech_prob", 0) < 0.6]


def extract_track(video: Path, index: int, out: Path) -> Path:
    """音声トラック index（0 始まり）を 16kHz モノラルの wav に抜き出す"""
    subprocess.run(
        [tool("ffmpeg"), "-v", "error", "-y", "-i", str(video), "-map", f"0:a:{index}", "-ac", "1", "-ar", "16000", str(out)],
        check=True,
    )
    return out


def is_echo(seg: dict, others: list[dict]) -> bool:
    """マイクが相手の声を拾っただけの行か（時間が重なり、文がほぼ同じ）。エコー除去の消し残しを拾う"""
    for o in others:
        if o["start"] < seg["end"] + 1 and seg["start"] < o["end"] + 1:
            if SequenceMatcher(None, o["text"], seg["text"]).ratio() > 0.6:
                return True
    return False


def transcribe(video: Path, work: Path, split: bool = True) -> list[tuple[dict, str | None]]:
    """(区間, 話者) の並び。音声が 3 本（相手＋自分 / 相手 / 自分）あれば 2 本目と 3 本目を別々に起こして話者を付ける。
    1 本しかない録画と、取り込んだもの（split=False。音声が何本あっても OBS の振り分けとは違う）は話者なしで起こす"""
    if not split or audio_stream_count(video) < 3:
        return [(s, None) for s in whisper(video)]
    remote_wav = extract_track(video, 1, work / "remote.wav")
    me_wav = extract_track(video, 2, work / "me.wav")
    try:  # スピーカーで聞いたときにマイクへ回り込んだ相手の声を、音のうちに消す（aec.py）
        me_wav = aec.cancel_echo_file(me_wav, remote_wav, work / "me-clean.wav")
    except Exception as e:  # noqa: BLE001 — 消せなくても文字起こしは続ける（下の is_echo が残りを拾う）
        log(f"エコー除去に失敗、マイクの音のまま起こします: {e!r}")
    remote = whisper(remote_wav)
    me = [s for s in whisper(me_wav) if not is_echo(s, remote)]
    segs = [(s, "相手") for s in remote] + [(s, "自分") for s in me]
    return sorted(segs, key=lambda x: x[0]["start"])


def write_transcript(segs: list[tuple[dict, str | None]], txt: Path, srt: Path, header: str) -> None:
    def line(s: dict, who: str | None) -> str:
        return f"［{who}］{s['text'].strip()}" if who else s["text"].strip()

    with txt.open("w", encoding="utf-8") as f:
        f.write(header + "\n\n")
        for s, who in segs:
            f.write(f"[{hms(s['start'])}] {line(s, who)}\n")
    with srt.open("w", encoding="utf-8") as f:
        for i, (s, who) in enumerate(segs, 1):
            f.write(f"{i}\n{srt_time(s['start'])} --> {srt_time(s['end'])}\n{line(s, who)}\n\n")


def unique_dir(base: Path) -> Path:
    p, n = base, 2
    while p.exists():
        p, n = base.with_name(f"{base.name} ({n})"), n + 1
    return p


def video_is_black(video: Path) -> bool:
    """映像が最初から最後まで黒いか。キーフレーム（2 秒ごと）だけを見るので、長い録画でも速い。
    音声だけの録画で映像を捨てる前の確かめ。画面やカメラが映っていたら捨てない"""
    r = subprocess.run(
        [tool("ffmpeg"), "-v", "info", "-skip_frame", "nokey", "-i", str(video), "-map", "0:v:0",
         "-vf", "signalstats,metadata=mode=print:key=lavfi.signalstats.YMAX", "-f", "null", "-"],
        capture_output=True, text=True, check=True,
    )
    peaks = [int(float(v)) for v in re.findall(r"signalstats\.YMAX=([\d.]+)", r.stderr)]
    return bool(peaks) and max(peaks) <= 40  # 黒は 16（Limited）。少しの揺れは許す


def audio_only(video: Path, out: Path) -> Path:
    """映像を捨てて音声（3 本とも）だけの m4a にする。再エンコードしない"""
    subprocess.run([tool("ffmpeg"), "-v", "error", "-y", "-i", str(video), "-map", "0:a", "-c", "copy", str(out)], check=True)
    return out


def write_info(out: Path, meta: dict, start: dt.datetime, imported: bool) -> None:
    """iPhone 版と共通の 情報.json を置く（docs/recording-folder.md）"""
    parts = sorted(p.name for p in out.iterdir() if p.suffix.lower() in {".mp4", ".mov", ".m4v", ".mkv", ".m4a", ".mp3", ".wav"})
    info = {
        "名前": meta.get("title") or DEFAULT_TITLE,
        "録り始め": start.astimezone().isoformat(timespec="seconds"),
        "タグ": [t for t in meta.get("tags", []) if isinstance(t, str) and t],
        "録った端末": "取り込み" if imported else "Mac",
        "パート": parts,
    }
    (out / "情報.json").write_text(json.dumps(info, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def handle(video: Path, dest: Path) -> None:
    start = started_at(video)
    length = duration_seconds(video)
    meta = meta_of(video)
    label = f"{start:%Y-%m-%d %H%M} {safe(meta.get('title') or DEFAULT_TITLE)}"  # 先頭の日時はアプリの名前変更でも残す
    log(f"処理開始: {video.name} ({hms(length)}) → {label}")

    work = WORK / video.stem
    work.mkdir(parents=True, exist_ok=True)
    txt, srt = work / f"{label} 文字起こし.txt", work / f"{label} 文字起こし.srt"
    imported = meta.get("source") == "import"
    segs = transcribe(video, work, split=not imported)
    header = f"{label}\n{'撮影' if imported else '録画'}開始 {start:%Y-%m-%d %H:%M}　長さ {hms(length)}　（whisper で文字起こし。固有名詞は誤りがあり得る）\n"
    if any(who for _, who in segs):
        header += "［相手］は Mac から出た音、［自分］はマイクの音。相手側に何人いても［相手］にまとまる"
    else:
        header += "音声が 1 本なので、話者（［相手］［自分］）は分けていない"
    write_transcript(segs, txt, srt, header)

    if not dest.exists():
        raise RuntimeError(f"保存先が見えません: {dest}")
    out = unique_dir(dest / label)
    out.mkdir(parents=True)
    shutil.move(str(txt), out / txt.name)
    shutil.move(str(srt), out / srt.name)
    drop_video = meta.get("mode") == "audio"
    if drop_video and not video_is_black(video):
        log("音声だけの指定でしたが映像が映っているので、動画のまま置きます")
        drop_video = False
    if drop_video:
        m4a = audio_only(video, work / f"{label}.m4a")
        shutil.move(str(m4a), out / m4a.name)
        video.unlink()
    else:
        shutil.move(str(video), out / f"{label}{video.suffix}")
    write_info(out, meta, start, imported)
    video.with_suffix(".json").unlink(missing_ok=True)
    shutil.rmtree(work, ignore_errors=True)
    log(f"保存しました: {out}")
    notify("会議の録画を保存しました", label)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out", required=True, type=Path, help="処理した録画を置くフォルダ")
    args = ap.parse_args()
    RAW.mkdir(parents=True, exist_ok=True)
    with (HOME / "lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log("別の処理が動いているので終わります")
            return 0
        for video in sorted(p for p in RAW.iterdir() if p.suffix.lower() in MEDIA):
            failed = video.with_suffix(video.suffix + ".failed")
            if failed.exists() or in_use(video):
                continue
            try:
                handle(video, args.out.expanduser())
            except Exception as e:  # noqa: BLE001 — 1 本の失敗で他を止めない
                log(f"失敗: {video.name}: {e!r}")
                failed.write_text(f"{dt.datetime.now().astimezone().isoformat()} {e!r}\n", encoding="utf-8")
                notify("会議の録画の処理に失敗しました", f"{video.name}。アプリから再試行できます")
    return 0


if __name__ == "__main__":
    sys.exit(main())
