"""OBS に「会議録画」のプロファイルとシーンコレクションを書く。OBS を終了してから実行する。

録るもの: 映像（下の 3 つのどれか）、Mac が鳴らす音（相手の声）、既定のマイク（自分の声）。
映像は環境変数 MR_MODE で選ぶ（会議録画.app が渡す）。
  screen  ディスプレイ全体（既定）。MR_DISPLAY にディスプレイの UUID、空ならメインディスプレイ
  camera  Web カメラ。MR_CAMERA にカメラの uniqueID（AVCaptureDevice）
  audio   映像なし（黒い画面のまま録り、process.py が音声だけの .m4a にする）
出力: ~/Library/Application Support/MeetingRecorder/raw に hybrid MP4（落ちても途中まで残る形式）。H.264 はハードウェア。
音声は 3 本（相手＋自分 / 相手 / 自分）。
"""

from __future__ import annotations

import json
import os
import re
import uuid
from pathlib import Path

OBS = Path.home() / "Library/Application Support/obs-studio"
NAME = "会議録画"
# 生の録画はアプリ専用の場所に置き、処理してから保存先へ移す（process.py）
MR_HOME = Path(os.environ.get("MR_HOME", Path.home() / "Library/Application Support/MeetingRecorder"))
OUT_DIR = MR_HOME / "raw"
STOP_SCRIPT = Path(__file__).resolve().parent / "stop-on-request.lua"

# 音声は 3 本に分けて録る。1: 相手＋自分（再生用）、2: 相手だけ、3: 自分だけ。
# 2 と 3 を別々に文字起こしすると、行ごとに［相手］［自分］を付けられる（process.py）。
# 音源ごとの振り分けは source() の mixers（ビット 0 = トラック 1）で決める。
TRACK_REMOTE, TRACK_MIC = 0b011, 0b101

PROFILE_INI = f"""[General]
Name={NAME}

[Output]
Mode=Advanced
FilenameFormatting=%CCYY-%MM-%DD %hh-%mm-%ss

[AdvOut]
RecType=Standard
RecFilePath={OUT_DIR}
RecFormat2=hybrid_mp4
RecEncoder=com.apple.videotoolbox.videoencoder.ave.avc
RecAudioEncoder=CoreAudio_AAC
RecTracks=7
RecUseRescale=false
Track1Bitrate=160
Track2Bitrate=128
Track3Bitrate=128
Track1Name=相手と自分
Track2Name=相手
Track3Name=自分

[Video]
BaseCX=1920
BaseCY=1080
OutputCX=1920
OutputCY=1080
FPSType=0
FPSCommon=15
ScaleType=bicubic
ColorFormat=NV12
ColorSpace=709
ColorRange=Partial

[Audio]
SampleRate=48000
ChannelSetup=Stereo
"""

# Advanced モードの録画エンコーダの設定（プロファイルの recordEncoder.json）
RECORD_ENCODER = {"bitrate": 2000, "rate_control": "ABR", "keyint_sec": 2, "profile": "high"}


def source(name: str, sid: str, settings: dict, mixers: int = 255) -> dict:
    return {
        "name": name, "uuid": str(uuid.uuid4()), "id": sid, "versioned_id": sid,
        "settings": settings, "mixers": mixers, "sync": 0, "flags": 0,
        "volume": 1.0, "balance": 0.5, "enabled": True, "muted": False,
        "monitoring_type": 0, "private_settings": {},
    }


def item(src: dict, item_id: int, video: bool) -> dict:
    it = {
        "name": src["name"], "source_uuid": src["uuid"], "visible": True, "locked": True,
        "rot": 0.0, "align": 5, "id": item_id, "pos": {"x": 0.0, "y": 0.0},
        "scale": {"x": 1.0, "y": 1.0}, "bounds_type": 0, "bounds_align": 0,
        "bounds": {"x": 0.0, "y": 0.0},
    }
    if video:  # キャンバス (1920x1080) に収まるよう縦横比を保って縮める
        it.update(bounds_type=2, bounds={"x": 1920.0, "y": 1080.0})
    return it


def main_display_uuid() -> str:
    """いまのメインディスプレイの UUID。OBS は空だと「Invalid target display ID: 0」で黒画面になる。
    外部モニタの抜き差しで変わるので、録画を始めるたびに rec-toggle から書き直す。"""
    import ctypes
    import ctypes.util

    cg = ctypes.CDLL(ctypes.util.find_library("CoreGraphics"))
    cs = ctypes.CDLL(ctypes.util.find_library("ColorSync"))
    cf = ctypes.CDLL(ctypes.util.find_library("CoreFoundation"))
    cg.CGMainDisplayID.restype = ctypes.c_uint32
    cs.CGDisplayCreateUUIDFromDisplayID.restype = ctypes.c_void_p
    cs.CGDisplayCreateUUIDFromDisplayID.argtypes = [ctypes.c_uint32]
    cf.CFUUIDCreateString.restype = ctypes.c_void_p
    cf.CFUUIDCreateString.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    cf.CFStringGetCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
    uid = cs.CGDisplayCreateUUIDFromDisplayID(cg.CGMainDisplayID())
    buf = ctypes.create_string_buffer(64)
    cf.CFStringGetCString(cf.CFUUIDCreateString(None, uid), buf, 64, 0x08000100)  # UTF-8
    return buf.value.decode()


def video_source(mode: str) -> dict | None:
    """録る映像の音源。音声だけなら None"""
    if mode == "camera":
        # 1280x720 で足りる。カメラ側のマイク（iPhone など）は使わない（自分の声はマイクの音源で録る）
        return source("カメラ", "macos-avcapture", {
            "device": os.environ.get("MR_CAMERA", ""), "use_preset": True,
            "preset": "AVCaptureSessionPreset1280x720", "enable_audio": False,
        }, mixers=0)
    if mode == "audio":
        return None
    display = os.environ.get("MR_DISPLAY") or main_display_uuid()
    return source("画面", "screen_capture", {"type": 0, "display_uuid": display, "show_cursor": True})


def scene_collection(mode: str) -> dict:
    desktop = source("相手の声（Mac の音）", "sck_audio_capture", {"type": 0}, mixers=TRACK_REMOTE)
    video = video_source(mode)
    srcs = [video, desktop] if video else [desktop]
    items = [item(s, i, s is video) for i, s in enumerate(srcs, 1)]
    scene = source("会議", "scene", {"id_counter": len(items), "custom_size": False, "items": items}, mixers=0)
    mic = source("自分の声（マイク）", "coreaudio_input_capture", {"device_id": "default"}, mixers=TRACK_MIC)
    return {
        "name": NAME,
        "AuxAudioDevice1": mic,
        "current_scene": "会議", "current_program_scene": "会議",
        "scene_order": [{"name": "会議"}],
        "sources": [scene, *srcs],
        "groups": [], "transitions": [], "current_transition": "Fade",
        "transition_duration": 300, "quick_transitions": [], "saved_projectors": [],
        "modules": {"scripts-tool": [{"path": str(STOP_SCRIPT), "settings": {}}]},
    }


def set_ini(path: Path, section: str, key: str, value: str) -> None:
    text = path.read_text(encoding="utf-8")
    pat = re.compile(rf"(^\[{re.escape(section)}\][^\[]*?^){re.escape(key)}=.*$", re.M | re.S)
    if pat.search(text):
        text = pat.sub(rf"\g<1>{key}={value}", text, count=1)
    else:
        text = re.sub(rf"^\[{re.escape(section)}\]\n", f"[{section}]\n{key}={value}\n", text, count=1, flags=re.M)
    path.write_text(text, encoding="utf-8")


def enable_websocket() -> Path:
    """アプリの「録る前に確かめる」が OBS から映像と音量を受け取るため、OBS の外部操作 (obs-websocket) を有効にする。
    パスワード必須のまま。OBS が動いている間だけ 4455 番で待ち受ける（待ち受けの範囲は絞れない）。"""
    import secrets

    path = OBS / "plugin_config/obs-websocket/config.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    conf = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
    if len(conf.get("server_password", "")) < 16:
        conf["server_password"] = secrets.token_urlsafe(24)
    conf.update(server_enabled=True, auth_required=True, alerts_enabled=False, first_load=False)
    conf.setdefault("server_port", 4455)
    path.write_text(json.dumps(conf, indent=2), encoding="utf-8")
    path.chmod(0o600)
    return path


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    prof = OBS / "basic/profiles" / NAME
    prof.mkdir(parents=True, exist_ok=True)
    (prof / "basic.ini").write_text(PROFILE_INI, encoding="utf-8")
    (prof / "recordEncoder.json").write_text(json.dumps(RECORD_ENCODER), encoding="utf-8")
    scenes = OBS / "basic/scenes" / f"{NAME}.json"
    mode = os.environ.get("MR_MODE", "screen")
    if mode not in ("screen", "camera", "audio"):
        mode = "screen"
    scenes.write_text(json.dumps(scene_collection(mode), ensure_ascii=False, indent=2), encoding="utf-8")
    user_ini = OBS / "user.ini"
    set_ini(user_ini, "General", "ConfirmOnExit", "false")  # 終了＝録画停止なので確認を出さない
    ws = enable_websocket()
    print(f"書きました: {prof / 'basic.ini'}\n書きました: {scenes}\n更新しました: {user_ini}\n更新しました: {ws}")


if __name__ == "__main__":
    main()
