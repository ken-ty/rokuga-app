"""録画の頭と終わりを切る（docs/recording-folder.md の「切る」）。

    python trim.py <動画か音声のファイル> <残す始め 秒> <残す終わり 秒> <元を置くフォルダ>

動画は変換せずに切る（-c copy。切れ目はキーフレームに寄るので 1〜2 秒ずれることがある）。
元のファイルは <元を置くフォルダ> に移す。会議録画.app が「元に戻す」に使い、要らなくなったら消す。
フォルダの動画が 1 本だけのときは、文字起こしの行も残す範囲だけ残して時刻を詰める。
分けて録ったパートが何本かあるフォルダでは、文字起こしはつないだ時間なので触らない。
"""

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from merge import INFO, LINE_RE, MEDIA, hms, probe, read_srt, srt_time, tool


def cut_transcript(txt: Path, srt: Path, start: float, end: float, length: float) -> None:
    if txt.exists():
        out = []
        for line in txt.read_text(encoding="utf-8").splitlines():
            if m := LINE_RE.match(line):
                h, mi, s, text = m.groups()
                t = int(h) * 3600 + int(mi) * 60 + int(s)
                if start - 0.5 <= t < end:
                    out.append(f"[{hms(max(0, t - start))}] {text}")
            else:
                out.append(re.sub(r"長さ \d+:\d{2}:\d{2}", f"長さ {hms(length)}", line))
        txt.write_text("\n".join(out) + "\n", encoding="utf-8")
    if srt.exists():
        subs = [(a, b, t) for a, b, t in read_srt(srt) if start - 0.5 <= a < end]
        srt.write_text("".join(f"{i}\n{srt_time(max(0, a - start))} --> {srt_time(min(b, end) - start)}\n{t}\n\n"
                               for i, (a, b, t) in enumerate(subs, 1)), encoding="utf-8")


def trim(media: Path, start: float, end: float, backup: Path) -> dict:
    folder = media.parent
    if end - start < 1:
        raise RuntimeError("残す長さが 1 秒より短いです")
    out = folder / f".切った途中{media.suffix.lower()}"
    subprocess.run([tool("ffmpeg"), "-v", "error", "-y", "-ss", f"{start:.3f}", "-to", f"{end:.3f}", "-i", str(media),
                    "-map", "0", "-c", "copy", "-avoid_negative_ts", "make_zero", "-movflags", "+faststart", str(out)],
                   check=True, capture_output=True, text=True)
    length = float(probe(out)["format"].get("duration", end - start))

    info = json.loads((folder / INFO).read_text(encoding="utf-8")) if (folder / INFO).exists() else {}
    medias = [p for p in folder.iterdir() if p.suffix.lower() in MEDIA and not p.name.startswith(".")]
    label = media.stem
    txt, srt = folder / f"{label} 文字起こし.txt", folder / f"{label} 文字起こし.srt"
    # つないだ動画を切ったときは、つないだ時間の文字起こしをそのまま詰められる
    joined = info.get("つないだ動画") == media.name
    touch = len(medias) == 1 or joined

    backup.mkdir(parents=True, exist_ok=True)
    moved = [media] + ([txt, srt] if touch else [])
    for f in moved:
        if f.exists():
            shutil.copy2(f, backup / f.name)
    out.replace(media)
    if touch:
        cut_transcript(txt, srt, start, end, length)
    return {"length": length, "transcript": touch, "backup": str(backup)}


def main() -> int:
    try:
        media, start, end, backup = Path(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3]), Path(sys.argv[4])
        print(json.dumps(trim(media, start, end, backup), ensure_ascii=False))
        return 0
    except subprocess.CalledProcessError as e:
        print(f"ffmpeg で切れませんでした: {e.stderr.strip()[-400:]}", file=sys.stderr)
    except Exception as e:  # noqa: BLE001
        print(str(e), file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
