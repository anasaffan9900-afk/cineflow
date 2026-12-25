"""Real-time Optical-Flow 60fps VapourSynth filter for CineFlow 60."""
from fractions import Fraction
import os
import vapoursynth as vs

core = vs.core
core.num_threads = min(8, os.cpu_count() or 4)
core.max_cache_size = 512
clip = video_in

src_fps = float(globals().get("container_fps", 24.0) or 24.0)
dst_fps = float(globals().get("display_fps", 60.0) or 60.0)
if dst_fps < 50.0:
    dst_fps = 60.0

if src_fps >= dst_fps - 2.0:
    clip.set_output()
else:
    # Snap standard cinema rates cleanly to prevent NTSC 1000/1001 A/V drift.
    if abs(src_fps - 23.976) < 0.05:
        src_num, src_den = 24000, 1001
        out_num, out_den = 60000, 1001
    elif abs(src_fps - 29.97) < 0.05:
        src_num, src_den = 30000, 1001
        out_num, out_den = 60000, 1001
    else:
        frac = Fraction(src_fps).limit_denominator(1001)
        src_num, src_den = frac.numerator, frac.denominator
        out_num, out_den = int(round(dst_fps)), 1

    clip = core.std.AssumeFPS(clip, fpsnum=src_num, fpsden=src_den)

    if clip.format.bits_per_sample > 8 or clip.format.color_family != vs.YUV:
        clip = core.resize.Bicubic(clip, format=vs.YUV420P8)

    # Cap real-time optical flow working size at 1080p (even mod-4) so 1440p/4K never stalls or OOMs.
    if clip.width > 1920 or clip.height > 1080:
        scale = min(1920.0 / clip.width, 1080.0 / clip.height)
        nw = max(64, int(clip.width * scale) // 4 * 4)
        nh = max(64, int(clip.height * scale) // 4 * 4)
        clip = core.resize.Bicubic(clip, width=nw, height=nh, format=vs.YUV420P8)

    try:
        # Low-latency BlockFPS so real-time 60fps stays locked to audio on 720p/1080p/4K.
        blk = 32 if clip.height >= 1000 else 16
        sup = core.mv.Super(clip, pel=1, hpad=blk, vpad=blk)
        bvec = core.mv.Analyse(sup, isb=True, blksize=blk, overlap=0, search=2, dct=0)
        fvec = core.mv.Analyse(sup, isb=False, blksize=blk, overlap=0, search=2, dct=0)
        out = core.mv.BlockFPS(
            clip,
            sup,
            bvec,
            fvec,
            num=out_num,
            den=out_den,
            mode=3,
            thscd1=400,
            thscd2=130,
        )
        out.set_output()
    except Exception:
        clip.set_output()
