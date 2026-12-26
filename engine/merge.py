"""分けて録った会議を 1 つのフォルダにまとめる（docs/recording-folder.md の「まとめる」）。

    python merge.py <フォルダ> <フォルダ> ... [--keep-parts]

いちばん早いフォルダに、ほかのパートを移し、つないだ動画と、つないだ時間で並べ直した文字起こしを置く。
ゴミ箱に入れるもの（空になった元のフォルダ、消すと決めたパート）は、自分では消さずに結果の JSON で返す。
会議録画.app が受け取ってゴミ箱に入れる（Drive の上でも戻せるように）。標準ライブラリと ffmpeg だけを使う。
"""

import datetime as dt
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

MEDIA = {".mp4", ".mov", ".m4v", ".mkv", ".m4a", ".mp3", ".wav", ".aac", ".caf", ".aiff", ".aif"}
AUDIO = {".m4a", ".mp3", ".wav", ".aac", ".caf", ".aiff", ".aif"}
LABEL_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2}) (\d{2})(\d{2})")
LINE_RE = re.compile(r"^\[(\d+):(\d{2}):(\d{2})\] ?(.*)$")
SRT_TIME = re.compile(r"(\d+):(\d{2}):(\d{2}),(\d{3}) --> (\d+):(\d{2}):(\d{2}),(\d{3})")
INFO = "情報.json"


def tool(name: str) -> str:
    path = shutil.which(name) or next(
        (p for p in (f"/opt/homebrew/bin/{name}", f"/usr/local/bin/{name}") if Path(p).exists()), None)
    if not path:
        raise RuntimeError(f"{name} が見つかりません（brew install {name}）")
    return path


def probe(path: Path) -> dict:
    r = subprocess.run([tool("ffprobe"), "-v", "error", "-show_entries",
                        "format=duration:stream=codec_type,codec_name,width,height,sample_rate,channels",
                        "-of", "json", str(path)], capture_output=True, text=True, check=True)
    return json.loads(r.stdout)


def hms(sec: float) -> str:
    s = int(round(sec))
    return f"{s // 3600:02d}:{s % 3600 // 60:02d}:{s % 60:02d}"


def srt_time(sec: float) -> str:
    ms = int(round(sec * 1000))
    return f"{ms // 3600000:02d}:{ms % 3600000 // 60000:02d}:{ms % 60000 // 1000:02d},{ms % 1000:03d}"


class Part:
    """元のフォルダ 1 つ"""

    def __init__(self, folder: Path):
        self.folder = folder
        self.info = json.loads((folder / INFO).read_text(encoding="utf-8")) if (folder / INFO).exists() else {}
        joined = self.info.get("つないだ動画")
        self.media = sorted(p for p in folder.iterdir() if p.suffix.lower() in MEDIA and p.name != joined)
        if not self.media:
            raise RuntimeError(f"動画も音声も入っていません: {folder.name}")
        if joined:  # 前にまとめたもの。つないだ 1 本は作り直すので捨てる
            self.stale = folder / joined
        else:
            self.stale = None
        self.label = self.media[0].stem
        m = re.match(r"^(.*) \d+$", self.label)
        if len(self.media) > 1 and m:
            self.label = m.group(1)
        self.start = self._start()
        self.txt = folder / f"{self.label} 文字起こし.txt"
        self.srt = folder / f"{self.label} 文字起こし.srt"

    def _start(self) -> dt.datetime:
        if s := self.info.get("録り始め"):
            return dt.datetime.fromisoformat(s)
        m = LABEL_RE.match(self.folder.name)
        if not m:
            raise RuntimeError(f"録り始めの時刻が分かりません: {self.folder.name}")
        y, mo, d, h, mi = map(int, m.groups())
        return dt.datetime(y, mo, d, h, mi).astimezone()

    @property
    def title(self) -> str:
        return self.info.get("名前") or self.label[len("2026-01-01 0000 "):] or "会議"


def read_txt(path: Path) -> tuple[list[str], list[tuple[float, str]]]:
    """見出し（最初の空行まで）と、[時刻] 本文 の並び"""
    if not path.exists():
        return [], []
    lines = path.read_text(encoding="utf-8").splitlines()
    head, body, in_head = [], [], True
    for line in lines:
        if in_head:
            if line.strip() == "":
                in_head = False
            else:
                head.append(line)
            continue
        if m := LINE_RE.match(line):
            h, mi, s, text = m.groups()
            body.append((int(h) * 3600 + int(mi) * 60 + int(s), text))
        elif line.startswith("──"):
            continue  # 前にまとめたときの境目の見出し
        elif body and line.strip():
            body[-1] = (body[-1][0], body[-1][1] + " " + line.strip())
    return head, body


def read_srt(path: Path) -> list[tuple[float, float, str]]:
    if not path.exists():
        return []
    out = []
    for block in re.split(r"\n\s*\n", path.read_text(encoding="utf-8").strip()):
        rows = block.splitlines()
        t = next((SRT_TIME.search(r) for r in rows if SRT_TIME.search(r)), None)
        if not t:
            continue
        g = list(map(int, t.groups()))
        a = g[0] * 3600 + g[1] * 60 + g[2] + g[3] / 1000
        b = g[4] * 3600 + g[5] * 60 + g[6] + g[7] / 1000
        text = "\n".join(rows[[i for i, r in enumerate(rows) if SRT_TIME.search(r)][0] + 1:])
        out.append((a, b, text))
    return out


def same_format(infos: list[dict]) -> bool:
    def key(i: dict) -> list:
        return [(s.get("codec_type"), s.get("codec_name"), s.get("width"), s.get("height"),
                 s.get("sample_rate"), s.get("channels")) for s in i["streams"]
                if s.get("codec_type") in ("video", "audio")]
    return all(key(i) == key(infos[0]) for i in infos)


def concat(files: list[Path], infos: list[dict], out: Path) -> None:
    ff = tool("ffmpeg")
    if same_format(infos):
        lst = out.with_suffix(".txt.tmp")
        lst.write_text("".join(f"file '{str(f).replace(chr(39), chr(39) + chr(92) + chr(39) + chr(39))}'\n" for f in files), encoding="utf-8")
        try:
            cmd = [ff, "-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", str(lst), "-c", "copy"]
            if out.suffix == ".mp4" and any(s.get("codec_name") == "hevc" for s in infos[0]["streams"]):
                cmd += ["-tag:v", "hvc1"]
            subprocess.run(cmd + ["-movflags", "+faststart", str(out)], check=True)
        finally:
            lst.unlink(missing_ok=True)
        return
    # 形式が違う（iPhone の HEVC と Mac の H.264 など）。最初のパートの大きさにそろえて変換する
    video = any(s.get("codec_type") == "video" for s in infos[0]["streams"])
    args, chains = [], []
    v0 = next((s for s in infos[0]["streams"] if s.get("codec_type") == "video"), {})
    w, h = v0.get("width", 1920), v0.get("height", 1080)
    for i, f in enumerate(files):
        args += ["-i", str(f)]
        if video:
            chains.append(f"[{i}:v]scale={w}:{h}:force_original_aspect_ratio=decrease,pad={w}:{h}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30[v{i}];")
        chains.append(f"[{i}:a]aresample=48000,aformat=channel_layouts=stereo[a{i}];")
    pairs = "".join(f"[v{i}][a{i}]" if video else f"[a{i}]" for i in range(len(files)))
    graph = "".join(chains) + f"{pairs}concat=n={len(files)}:v={1 if video else 0}:a=1" + ("[v][a]" if video else "[a]")
    maps = ["-map", "[v]", "-map", "[a]"] if video else ["-map", "[a]"]
    enc = ["-c:v", "h264_videotoolbox", "-b:v", "6M"] if video else []
    subprocess.run([ff, "-y", "-v", "error", *args, "-filter_complex", graph, *maps, *enc,
                    "-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart", str(out)], check=True)


def merge(folders: list[Path], keep_parts: bool) -> dict:
    parts = sorted((Part(f) for f in folders), key=lambda p: p.start)
    first = parts[0]
    target, label = first.folder, first.label
    if first.stale:
        first.stale.unlink(missing_ok=True)

    # パートを「<label> 1.mov」「<label> 2.mp4」… にそろえて、いちばん早いフォルダに集める
    media: list[tuple[Part, Path]] = [(p, m) for p in parts for m in p.media]
    moved: list[Path] = []
    tmp = []
    for i, (p, m) in enumerate(media, 1):
        t = target / f".merge-{i}{m.suffix.lower()}"
        shutil.move(str(m), t)
        tmp.append(t)
    for i, t in enumerate(tmp, 1):
        dest = target / f"{label} {i}{t.suffix}"
        t.rename(dest)
        moved.append(dest)

    infos = [probe(m) for m in moved]
    durations = [float(i["format"].get("duration", 0)) for i in infos]

    # 文字起こしを、つないだ時間に並べ直す
    head: list[str] = []
    lines: list[str] = []
    subs: list[tuple[float, float, str]] = []
    offset = 0.0
    k = 0
    for p in parts:
        h, body = read_txt(p.txt)
        if not head and h:
            head = h
        srt = read_srt(p.srt)
        n = len(p.media)
        span = sum(durations[k:k + n])
        lines.append(f"── パート {k + 1}{'〜' + str(k + n) if n > 1 else ''}（{p.start:%H:%M} から）──")
        lines += [f"[{hms(offset + t)}] {text}" for t, text in body]
        subs += [(offset + a, offset + b, text) for a, b, text in srt]
        offset += span
        k += n
    total = sum(durations)
    if head:
        head[0] = label
        if len(head) > 1:
            head[1] = re.sub(r"長さ \d+:\d{2}:\d{2}", f"長さ {hms(total)}", head[1])
        head.insert(2, f"{len(moved)} 本に分けて録ったものをつないだ（合わせて {hms(total)}）。時刻はつないだ動画の中の時刻")
    txt, srt = target / f"{label} 文字起こし.txt", target / f"{label} 文字起こし.srt"
    txt.write_text("\n".join(head) + "\n\n" + "\n".join(lines) + "\n", encoding="utf-8")
    srt.write_text("".join(f"{i}\n{srt_time(a)} --> {srt_time(b)}\n{t}\n\n" for i, (a, b, t) in enumerate(subs, 1)), encoding="utf-8")
    for p in parts:  # 古い名前の文字起こし（いちばん早いフォルダの分は上で書き直した）
        for f in (p.txt, p.srt):
            if f.parent == target and f not in (txt, srt):
                f.unlink(missing_ok=True)

    # つなぐ
    kinds = {m.suffix.lower() in AUDIO for m in moved}
    joined = None
    if len(kinds) == 1:
        out = target / f"{label}{'.m4a' if kinds == {True} else '.mp4'}"
        concat(moved, infos, out)
        joined = out.name

    tags: list[str] = []
    for p in parts:
        tags += [t for t in p.info.get("タグ", []) if t not in tags]
    devices = []
    for p in parts:
        # 情報.json より前の録画は、iPhone なら .mov（HEVC）、Mac なら .mp4 で録っている
        d = p.info.get("録った端末") or ("iPhone" if p.media[0].suffix.lower() == ".mov" else "Mac")
        if d not in devices:
            devices.append(d)
    info = dict(first.info)
    info.update({
        "名前": first.title,
        "録り始め": first.start.isoformat(timespec="seconds"),
        "タグ": tags,
        "録った端末": "・".join(devices),
        "パート": [m.name for m in moved],
    })
    if joined:
        info["つないだ動画"] = joined
    else:
        info.pop("つないだ動画", None)
    trash = [str(p.folder) for p in parts[1:]]
    if joined and not keep_parts:
        trash += [str(m) for m in moved]
        info["パート"] = [joined]
    (target / INFO).write_text(json.dumps(info, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return {"folder": str(target), "joined": joined, "trash": trash}


def main() -> int:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) < 2:
        print("2 つ以上のフォルダを指定してください", file=sys.stderr)
        return 2
    try:
        print(json.dumps(merge([Path(a) for a in args], "--keep-parts" in sys.argv), ensure_ascii=False))
    except Exception as e:  # noqa: BLE001 — アプリに文で返す
        print(f"まとめられませんでした: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
