"""Offline 60fps mobile movie exporter using VapourSynth MVTools + Intel QuickSync."""

from __future__ import annotations

import json
import math
import subprocess
import time
from fractions import Fraction
from pathlib import Path
from typing import Callable

import numpy as np
import vapoursynth as vs

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def probe_media(path: str) -> dict:
    """Read video dimensions, fps, duration, and audio streams via ffprobe."""
    cmd = [
        "ffprobe",
        "-v",
        "quiet",
        "-print_format",
        "json",
        "-show_format",
        "-show_streams",
        path,
    ]
    raw = subprocess.check_output(cmd, creationflags=NO_WINDOW, text=True, encoding="utf-8", errors="replace")
    info = json.loads(raw)

    v_stream = next((s for s in info.get("streams", []) if s.get("codec_type") == "video"), None)
    if not v_stream:
        raise ValueError("No video stream found in file.")

    width = int(v_stream["width"])
    height = int(v_stream["height"])
    # Ensure even dimensions for YUV420P & hardware encoders.
    width -= width % 2
    height -= height % 2

    rate_str = v_stream.get("avg_frame_rate") or v_stream.get("r_frame_rate") or "24/1"
    try:
        fps_frac = Fraction(rate_str)
        if fps_frac <= 0 or fps_frac > 120:
            fps_frac = Fraction(24, 1)
    except Exception:
        fps_frac = Fraction(24, 1)

    duration = float(info.get("format", {}).get("duration") or v_stream.get("duration") or 0.0)

    audio_tracks = []
    for idx, s in enumerate(s for s in info.get("streams", []) if s.get("codec_type") == "audio"):
        tags = s.get("tags") or {}
        lang = tags.get("language") or "und"
        title = tags.get("title") or s.get("codec_name") or f"Track {idx + 1}"
        audio_tracks.append({"index": idx, "label": f"#{idx + 1}: {lang.upper()} ({title})"})

    return {
        "width": width,
        "height": height,
        "fps": float(fps_frac),
        "fps_num": fps_frac.numerator,
        "fps_den": fps_frac.denominator,
        "duration": duration,
        "audio_tracks": audio_tracks,
    }


def _export_24fps_mobile(
    input_path: str,
    output_path: str,
    codec: str,
    audio_index: int,
    meta: dict,
    progress_cb: Callable[[float, float, str], None] | None = None,
    cancel_check: Callable[[], bool] | None = None,
) -> bool:
    """Fast 24fps hardware-compatible MP4 export (zero-lag on all Android phones)."""
    duration = float(meta.get("duration") or 0.0)
    v_codec_args = (
        ["-c:v", "hevc_qsv", "-preset", "medium", "-global_quality", "18", "-tag:v", "hvc1"]
        if codec == "hevc"
        else ["-c:v", "h264_qsv", "-preset", "medium", "-profile:v", "high", "-level:v", "4.1", "-global_quality", "17", "-pix_fmt", "yuv420p"]
    )
    audio_map = f"0:a:{audio_index}?" if meta.get("audio_tracks") else "0:a:0?"
    cmd = [
        "ffmpeg",
        "-y",
        "-v",
        "error",
        "-progress",
        "pipe:1",
        "-i",
        input_path,
        "-map",
        "0:v:0",
        "-map",
        audio_map,
        *v_codec_args,
        "-c:a",
        "aac",
        "-b:a",
        "192k",
        "-ac",
        "2",
        "-movflags",
        "+faststart",
        output_path,
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8", errors="replace", creationflags=NO_WINDOW)
    t0 = time.perf_counter()
    cancelled = False
    try:
        if proc.stdout:
            for line in proc.stdout:
                if cancel_check and cancel_check():
                    cancelled = True
                    break
                line = line.strip()
                if line.startswith("out_time_us=") and duration > 0 and progress_cb:
                    try:
                        us = int(line.split("=", 1)[1])
                        done_sec = max(0.0, us / 1_000_000.0)
                        elapsed = max(0.01, time.perf_counter() - t0)
                        speed = done_sec / elapsed
                        pct = min(99.5, (done_sec / duration) * 100.0)
                        rem_sec = max(0.0, (duration - done_sec) / max(0.05, speed))
                        m, s = divmod(int(rem_sec), 60)
                        h_rem, m = divmod(m, 60)
                        eta = f"{h_rem}h {m:02d}m {s:02d}s" if h_rem > 0 else f"{m:02d}m {s:02d}s"
                        progress_cb(pct, speed, eta)
                    except Exception:
                        pass
        if cancelled:
            proc.terminate()
            proc.wait(timeout=3)
            Path(output_path).unlink(missing_ok=True)
            return False
        rc = proc.wait()
        if rc != 0:
            err = proc.stderr.read() if proc.stderr else ""
            raise RuntimeError(err.strip() or f"FFmpeg exited with code {rc}.")
    finally:
        if cancelled and proc.poll() is None:
            proc.terminate()

    if progress_cb:
        elapsed = max(0.01, time.perf_counter() - t0)
        speed = (duration / elapsed) if duration > 0 else 0.0
        progress_cb(100.0, speed, "Done!")
    return True


def export_60fps_mobile(
    input_path: str,
    output_path: str,
    preset: str = "fast",
    codec: str = "h264",
    audio_index: int = 0,
    target_fps: int = 60,
    progress_cb: Callable[[float, float, str], None] | None = None,
    cancel_check: Callable[[], bool] | None = None,
) -> bool:
    """Convert a movie offline to 24fps/60fps MP4 optimized for Android mobile playback.

    Returns True on completion, False if cancelled.
    """
    meta = probe_media(input_path)
    if preset == "mobile24":
        return _export_24fps_mobile(
            input_path=input_path,
            output_path=output_path,
            codec=codec,
            audio_index=audio_index,
            meta=meta,
            progress_cb=progress_cb,
            cancel_check=cancel_check,
        )
    w, h = meta["width"], meta["height"]
    src_fps = meta["fps"]
    duration = meta["duration"]

    effective_fps = 48 if preset == "mobile48" else int(target_fps)
    # Snap standard cinema rates cleanly to prevent NTSC 1000/1001 A/V drift.
    if abs(src_fps - 23.976) < 0.05:
        fps_frac = Fraction(24000, 1001)
        out_num, out_den = effective_fps * 1000, 1001
    elif abs(src_fps - 29.97) < 0.05:
        fps_frac = Fraction(30000, 1001)
        out_num, out_den = effective_fps * 1000, 1001
    else:
        fps_frac = Fraction(src_fps).limit_denominator(1001)
        out_num, out_den = effective_fps, 1

    est_in_frames = max(120, int(math.ceil(duration * float(fps_frac))) + 120)

    dec_cmd = [
        "ffmpeg",
        "-v",
        "error",
        "-i",
        input_path,
        "-vf",
        f"scale={w}:{h},fps={fps_frac.numerator}/{fps_frac.denominator}",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "yuv420p",
        "-",
    ]
    dec = subprocess.Popen(dec_cmd, stdout=subprocess.PIPE, creationflags=NO_WINDOW)
    t0 = time.perf_counter()
    cancelled = False
    enc = None

    try:
        frame_bytes = w * h * 3 // 2
        y_len = w * h
        uv_len = (w // 2) * (h // 2)

        core = vs.core
        blank = core.std.BlankClip(
            width=w,
            height=h,
            format=vs.YUV420P8,
            length=est_in_frames,
            fpsnum=fps_frac.numerator,
            fpsden=fps_frac.denominator,
        )

        eof_state = {"in_eof_idx": None, "last_good": None}

        def read_frame(n: int, f: vs.VideoFrame) -> vs.VideoFrame:
            raw = dec.stdout.read(frame_bytes)
            fout = f.copy()
            if len(raw) == frame_bytes:
                np.copyto(np.asarray(fout[0]), np.frombuffer(raw, np.uint8, y_len, 0).reshape(h, w))
                np.copyto(np.asarray(fout[1]), np.frombuffer(raw, np.uint8, uv_len, y_len).reshape(h // 2, w // 2))
                np.copyto(np.asarray(fout[2]), np.frombuffer(raw, np.uint8, uv_len, y_len + uv_len).reshape(h // 2, w // 2))
                eof_state["last_good"] = raw
            else:
                if eof_state["in_eof_idx"] is None:
                    eof_state["in_eof_idx"] = n
                if eof_state["last_good"] is not None:
                    last = eof_state["last_good"]
                    np.copyto(np.asarray(fout[0]), np.frombuffer(last, np.uint8, y_len, 0).reshape(h, w))
                    np.copyto(np.asarray(fout[1]), np.frombuffer(last, np.uint8, uv_len, y_len).reshape(h // 2, w // 2))
                    np.copyto(np.asarray(fout[2]), np.frombuffer(last, np.uint8, uv_len, y_len + uv_len).reshape(h // 2, w // 2))
            return fout

        src = core.std.ModifyFrame(blank, blank, read_frame)

        if src_fps >= effective_fps - 2.0:
            out_clip = src
            out_num, out_den = fps_frac.numerator, fps_frac.denominator
        else:
            sup = core.mv.Super(src, pel=1, hpad=16, vpad=16)
            if preset == "ultra":
                bv = core.mv.Analyse(sup, isb=True, blksize=16, overlap=4, search=3, dct=0)
                fv = core.mv.Analyse(sup, isb=False, blksize=16, overlap=4, search=3, dct=0)
                out_clip = core.mv.FlowFPS(
                    src, sup, bv, fv, num=out_num, den=out_den, mask=2, ml=100.0, thscd1=400, thscd2=130
                )
            else:
                bv = core.mv.Analyse(sup, isb=True, blksize=16, overlap=0, search=2, dct=0)
                fv = core.mv.Analyse(sup, isb=False, blksize=16, overlap=0, search=2, dct=0)
                out_clip = core.mv.BlockFPS(
                    src, sup, bv, fv, num=out_num, den=out_den, mode=3, thscd1=400, thscd2=130
                )
        out_fps = float(out_num) / float(out_den)

        v_codec_args = (
            ["-c:v", "hevc_qsv", "-preset", "faster", "-global_quality", "19", "-tag:v", "hvc1"]
            if codec == "hevc"
            else ["-c:v", "h264_qsv", "-preset", "faster", "-profile:v", "high", "-level:v", "4.1", "-global_quality", "18", "-pix_fmt", "yuv420p"]
        )
        audio_map = f"1:a:{audio_index}?" if meta["audio_tracks"] else "1:a:0?"

        enc_cmd = [
            "ffmpeg",
            "-y",
            "-v",
            "error",
            "-f",
            "yuv4mpegpipe",
            "-i",
            "-",
            "-ss",
            "0",
            "-i",
            input_path,
            "-map",
            "0:v:0",
            "-map",
            audio_map,
            *v_codec_args,
            "-c:a",
            "aac",
            "-b:a",
            "192k",
            "-ac",
            "2",
            "-movflags",
            "+faststart",
            output_path,
        ]
        enc = subprocess.Popen(enc_cmd, stdin=subprocess.PIPE, creationflags=NO_WINDOW)

        header = f"YUV4MPEG2 W{w} H{h} F{out_num}:{out_den} Ip A1:1 C420\n".encode("ascii")
        enc.stdin.write(header)

        ratio = float(out_fps) / float(fps_frac)
        max_out = len(out_clip)
        for i in range(max_out):
            if cancel_check and cancel_check():
                cancelled = True
                break

            frame = out_clip.get_frame(i)
            if eof_state["in_eof_idx"] is not None:
                eof_out_idx = int(math.floor(eof_state["in_eof_idx"] * ratio))
                if i >= eof_out_idx:
                    break

            enc.stdin.write(b"FRAME\n")
            for plane in range(3):
                enc.stdin.write(np.asarray(frame[plane]).tobytes())

            if progress_cb and (i % 30 == 0):
                done_sec = i / float(out_fps)
                elapsed = max(0.01, time.perf_counter() - t0)
                speed = done_sec / elapsed
                pct = min(99.5, (done_sec / duration) * 100.0) if duration > 0 else 0.0
                rem_sec = max(0.0, (duration - done_sec) / max(0.05, speed)) if duration > 0 else 0.0
                m, s = divmod(int(rem_sec), 60)
                h_rem, m = divmod(m, 60)
                eta = f"{h_rem}h {m:02d}m {s:02d}s" if h_rem > 0 else f"{m:02d}m {s:02d}s"
                progress_cb(pct, speed, eta)
    finally:
        try:
            if dec.stdout:
                dec.stdout.close()
            if dec.poll() is None:
                dec.terminate()
            dec.wait(timeout=2)
        except Exception:
            pass
        if enc is not None:
            try:
                if enc.stdin and not enc.stdin.closed:
                    enc.stdin.close()
            except Exception:
                pass
            if cancelled:
                try:
                    enc.terminate()
                except Exception:
                    pass
                try:
                    Path(output_path).unlink(missing_ok=True)
                except Exception:
                    pass
            else:
                rc = enc.wait()
                if rc != 0:
                    raise RuntimeError(f"FFmpeg encoder exited with code {rc}.")

    if progress_cb and not cancelled:
        elapsed = max(0.01, time.perf_counter() - t0)
        speed = (duration / elapsed) if duration > 0 else 0.0
        progress_cb(100.0, speed, "Done!")
    return not cancelled


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument("input_path")
    parser.add_argument("output_path")
    parser.add_argument("--preset", default="fast")
    parser.add_argument("--codec", default="h264")
    parser.add_argument("--audio", type=int, default=0)
    args = parser.parse_args()

    def _emit(pct: float, speed: float, eta: str) -> None:
        print(json.dumps({"pct": pct, "speed": speed, "eta": eta}), flush=True)

    export_60fps_mobile(
        args.input_path,
        args.output_path,
        preset=args.preset,
        codec=args.codec,
        audio_index=args.audio,
        progress_cb=_emit,
    )
