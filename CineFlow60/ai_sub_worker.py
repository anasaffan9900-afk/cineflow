"""Isolated subprocess worker for Fast Online + Turbo Batched AI Hinglish SRT generation."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import tempfile
import time
import wave

os.environ.setdefault("KMP_DUPLICATE_LIB_OK", "TRUE")
os.environ.setdefault("HF_HUB_DISABLE_SYMLINKS_WARNING", "1")

APP_DIR = Path(__file__).resolve().parent
if str(APP_DIR) not in sys.path:
    sys.path.insert(0, str(APP_DIR))

import sub_translator  # noqa: E402


def _emit(payload: dict) -> None:
    print(json.dumps(payload, ensure_ascii=False), flush=True)


def main() -> int:
    if len(sys.argv) < 3:
        _emit({"event": "error", "message": "Usage: ai_sub_worker.py <video_path> <out_srt_path>"})
        return 1

    video_path = sys.argv[1]
    out_path = Path(sys.argv[2])
    t_start = time.time()

    _emit({
        "event": "init",
        "total_sec": 100.0,
        "eta_sec": 6.0,
        "preview": "Searching instant studio English subtitle online...",
    })

    # 1. FAST PATH (~4-8 seconds total for entire 2h30m movie!)
    with tempfile.TemporaryDirectory() as td:
        online_srt = Path(td) / "online_eng.srt"
        if sub_translator.fetch_online_english_srt(video_path, online_srt):
            _emit({
                "event": "progress",
                "pct": 35.0,
                "done_sec": 35.0,
                "total_sec": 100.0,
                "eta_sec": 3.0,
                "cues": 0,
                "preview": "Subtitle downloaded! Converting to Hinglish...",
            })
            out_file, _ = sub_translator.translate_srt_to_target(
                online_srt,
                mode="hinglish",
                out_path=out_path,
                progress_cb=lambda done, tot: _emit({
                    "event": "progress",
                    "pct": round(35.0 + 64.0 * (done / max(1, tot)), 1),
                    "done_sec": done,
                    "total_sec": tot,
                    "eta_sec": max(1.0, (tot - done) / 250.0),
                    "cues": done,
                    "preview": f"Translated {done}/{tot} lines to Hinglish...",
                }),
            )
            _emit({
                "event": "done",
                "out_path": str(out_file),
                "cues": 1,
                "elapsed_sec": time.time() - t_start,
            })
            return 0

    # 2. TURBO OFFLINE AI FALLBACK (BatchedInferencePipeline + Single WAV + Energy VAD)
    audio_idx, total_dur = sub_translator._probe_audio_for_speech(video_path)
    if audio_idx is None:
        _emit({
            "event": "error",
            "message": "Online subtitle nahi mili aur video me English audio track bhi nahi hai.",
        })
        return 2
    if total_dur <= 0:
        _emit({"event": "error", "message": "Video duration read nahi ho payi."})
        return 3

    est_total = max(12.0, total_dur / 45.0)
    _emit({
        "event": "progress",
        "pct": 3.0,
        "done_sec": 0.0,
        "total_sec": total_dur,
        "eta_sec": est_total,
        "cues": 0,
        "preview": "Online subtitle nahi mili — Turbo Offline AI start ho rahi hai (extracting audio)...",
    })

    import numpy as np
    from faster_whisper import BatchedInferencePipeline

    with tempfile.TemporaryDirectory() as td:
        wav_path = Path(td) / "full.wav"
        if not sub_translator.extract_full_audio_wav(video_path, audio_idx, wav_path):
            _emit({"event": "error", "message": "Audio extract failed."})
            return 4
        with wave.open(str(wav_path), "rb") as wf:
            pcm = wf.readframes(wf.getnframes())
        audio = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0

    clips = sub_translator.build_speech_clips(audio)
    model = sub_translator._get_whisper_en()
    batched = BatchedInferencePipeline(model=model)

    all_cues: list[tuple[float, float, str]] = []
    batch_clips = 24
    t_work = time.time()

    for start_idx in range(0, len(clips), batch_clips):
        sub_clips = clips[start_idx:start_idx + batch_clips]
        segs, _ = batched.transcribe(
            audio,
            language="en",
            batch_size=16,
            beam_size=1,
            vad_filter=False,
            clip_timestamps=sub_clips,
        )
        raw_batch = [
            (s.start, s.end, s.text.strip())
            for s in segs
            if s.text.strip()
        ]
        if raw_batch:
            texts = [r[2] for r in raw_batch]
            translated: list[str] = []
            for k in range(0, len(texts), 24):
                tr, _ = sub_translator.translate_lines_batch(texts[k:k + 24], mode="hinglish")
                translated.extend(tr)
            for (st, en, _), tr_txt in zip(raw_batch, translated):
                all_cues.append((st, en, tr_txt))
            sub_translator._write_srt_cues(out_path, all_cues)

        done_pos = sub_clips[-1]["end"]
        elapsed = max(0.4, time.time() - t_work)
        speed = done_pos / elapsed
        eta_sec = max(0.0, total_dur - done_pos) / max(10.0, speed)
        pct = min(99.0, 5.0 + 94.0 * (done_pos / max(1.0, total_dur)))
        _emit({
            "event": "progress",
            "pct": round(pct, 1),
            "done_sec": done_pos,
            "total_sec": total_dur,
            "eta_sec": eta_sec,
            "cues": len(all_cues),
            "preview": all_cues[-1][2] if all_cues else "Scanning dialogue...",
        })

    if not all_cues:
        _emit({"event": "error", "message": "Audio me koi English dialogue detect nahi hua."})
        return 5

    sub_translator._write_srt_cues(out_path, all_cues)
    _emit({
        "event": "done",
        "out_path": str(out_path),
        "cues": len(all_cues),
        "elapsed_sec": time.time() - t_start,
    })
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
