"""English .srt/.vtt/.ass extractor and Natural Hinglish / Hindi subtitle translator for CineFlow 60."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import io
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import urllib.parse
import urllib.request
import wave
import zipfile
from pathlib import Path
from typing import Callable

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
BATCH_SEP_TOKEN = "88009911"
SRT_BLOCK_RE = re.compile(
    r"(\d+)\s*\r?\n(\d{2}:\d{2}:\d{2}[,\.]\d{3}\s*-->\s*\d{2}:\d{2}:\d{2}[,\.]\d{3}[^\r\n]*)\r?\n(.*?)(?=\r?\n\s*\r?\n|\Z)",
    re.DOTALL,
)
TAG_RE = re.compile(r"<[^>]+>|\{[^}]+\}")

_DEV_CONSONANTS = {
    "क": "k", "ख": "kh", "ग": "g", "घ": "gh", "ङ": "ng",
    "च": "ch", "छ": "chh", "ज": "j", "झ": "jh", "ञ": "ny",
    "ट": "t", "ठ": "th", "ड": "d", "ढ": "dh", "ण": "n",
    "त": "t", "थ": "th", "द": "d", "ध": "dh", "न": "n",
    "प": "p", "फ": "ph", "ब": "b", "भ": "bh", "म": "m",
    "य": "y", "र": "r", "ल": "l", "व": "v", "श": "sh",
    "ष": "sh", "स": "s", "ह": "h",
    "क़": "q", "ख़": "kh", "ग़": "gh", "ज़": "z", "ड़": "r", "ढ़": "rh", "फ़": "f",
}
_DEV_VOWELS = {
    "अ": "a", "आ": "aa", "इ": "i", "ई": "ee", "उ": "u", "ऊ": "oo",
    "ऋ": "ri", "ए": "e", "ऐ": "ai", "ओ": "o", "औ": "au", "अं": "am", "अः": "ah",
}
_DEV_MATRAS = {
    "ा": "a", "ि": "i", "ी": "ee", "ु": "u", "ू": "oo", "ृ": "ri",
    "े": "e", "ै": "ai", "ो": "o", "ौ": "au", "ं": "n", "ँ": "n", "ः": "h",
}

# Longer phrases MUST match before single words
_PHRASE_REPLACES: list[tuple[re.Pattern[str], str]] = [
    (re.compile(r"\benjoy\s+lenge\b", re.I), "enjoy karenge"),
    (re.compile(r"\bmere\s+saath\s+pitai\s+ki\b", re.I), "mujhe maara"),
    (re.compile(r"\bkar\s+me\b", re.I), "car me"),
    (re.compile(r"^hain,", re.I | re.M), "Haan,"),
    (re.compile(r"\bmad[ia]+\b", re.I), "Madea"),
    (re.compile(r"\bmaintain\b", re.I), "sambhal"),
    (re.compile(r"\b(?:vetan\s+mein?\s+badhotari|salary\s+(?:vriddhi|me\s+increment))\b", re.I), "salary me hike"),
    (re.compile(r"\bkharch\s+vahan\b", re.I), "afford"),
    (re.compile(r"\bvaastav\s+mein?\b|\bdarasal\b", re.I), "actually"),
    (re.compile(r"\bvyaktigat\s+roop\s+se\b", re.I), "personally"),
    (re.compile(r"\bsamjhauta\s+baithak\b", re.I), "compromise meeting"),
    (re.compile(r"\bki\s+vyavastha\s+karne\b", re.I), "arrange karne"),
    (re.compile(r"\bka\s+anand\s+le\b", re.I), "enjoy kar"),
    (re.compile(r"\bgolibari\s+ki\s+suchana\b", re.I), "firing ki news"),
    (re.compile(r"\bsuchit\s+karen\b", re.I), "inform karo"),
    (re.compile(r"\basliyat\s+mein?\b", re.I), "actually"),
    (re.compile(r"\bspasht\s+roop\s+se\b", re.I), "clearly"),
    (re.compile(r"\bsachmuch\s+mein?\b", re.I), "sach me"),
    (re.compile(r"\bkshama\s+karen\b|\bmaaf\s+kijiye\b|\bkshama\s+chahata\b", re.I), "sorry"),
    (re.compile(r"\bmujhse\s+maafi\s+mango\b", re.I), "mujhse sorry bolo"),
    (re.compile(r"\bdhanyavaad\b|\bdhanyavad\b", re.I), "thanks"),
    (re.compile(r"\baapka\s+swagat\s+hai\b", re.I), "welcome"),
    (re.compile(r"\bkripya\b", re.I), "please"),
    (re.compile(r"\bkya\s+aap\s+nishchit\s+hain?\b", re.I), "kya tum sure ho"),
    (re.compile(r"\bkya\s+bakwas\s+hai\b", re.I), "kya bakwaas hai"),
    (re.compile(r"\bkoi\s+baat\s+nahin?\b", re.I), "koi baat nahi"),
    (re.compile(r"\baavashyakta\s+hogi\b", re.I), "zaroorat padegi"),
    (re.compile(r"\baavashyakta\s+hai\b", re.I), "zaroorat hai"),
    (re.compile(r"\bplease\s+tension\s+na\s+karen\b", re.I), "please tension mat lo"),
    (re.compile(r"\bmujhe\s+aasha\s+hai\b", re.I), "umeed hai"),
]

_WORD_REPLACES: dict[str, str] = {
    # Natural Hinglish chat spellings
    "nahin": "nahi",
    "hun": "hoon",
    "han": "hain",
    "sar": "sir",
    "shriman": "sir",
    "kamishnar": "commissioner",
    "lakin": "lekin",
    "kyonki": "kyunki",
    "kyon": "kyun",
    "men": "me",
    "mein": "me",
    "hamen": "hume",
    "tumhen": "tumhe",
    "unhen": "unhe",
    "inhen": "inhe",
    "unhonne": "unhone",
    "vah": "wo",
    "wah": "wo",
    "yah": "ye",
    "ve": "wo log",
    "chahie": "chahiye",
    "chahata": "chahta",
    "chahati": "chahti",
    "chahate": "chahte",
    "lagata": "lagta",
    "lagati": "lagti",
    "lagate": "lagte",
    "karata": "karta",
    "karati": "karti",
    "karate": "karte",
    "chalaata": "chalata",
    "jaegi": "jayegi",
    "jaega": "jayega",
    "aayega": "aayega",
    "aayegi": "aayegi",
    # Everyday Hinglish replacements for Shuddh Sanskritized Hindi
    "vetan": "salary",
    "badhotari": "increment",
    "vriddhi": "hike",
    "darasal": "actually",
    "aavashyakta": "zaroorat",
    "avashyak": "zaroori",
    "zaroor": "zaroor",
    "jarur": "zaroor",
    "jarurat": "zaroorat",
    "vaastav": "actually",
    "vastav": "actually",
    "samasya": "problem",
    "samasyaon": "problems",
    "samadhan": "solution",
    "sahayata": "madad",
    "kshama": "sorry",
    "pratiksha": "intezaar",
    "prayas": "koshish",
    "prayatna": "koshish",
    "anurodh": "request",
    "vishwas": "bharosa",
    "shanka": "doubt",
    "chinta": "tension",
    "chintit": "tensed",
    "prashna": "sawaal",
    "uttar": "jawaab",
    "sandesh": "message",
    "sampark": "contact",
    "chetavani": "warning",
    "anumati": "permission",
    "adhikar": "haq",
    "swatantra": "free",
    "apradhi": "criminal",
    "hatya": "murder",
    "suraksha": "safety",
    "pariksha": "exam",
    "vidyalaya": "school",
    "mahavidyalaya": "college",
    "chikitsak": "doctor",
    "chikitsalaya": "hospital",
    "aspatal": "hospital",
    "aushadhi": "dawai",
    "nyayalaya": "court",
    "vaahan": "gaadi",
    "durghatna": "accident",
    "ghatna": "incident",
    "sthiti": "haalat",
    "parivartan": "change",
    "avsar": "mauka",
    "bhavishya": "future",
    "samay": "time",
    "vishesh": "special",
    "sadhaaran": "normal",
    "sambhav": "possible",
    "asambhav": "impossible",
    "nishchit": "pakka",
    "yadi": "agar",
    "parantu": "par",
    "kintu": "lekin",
    "athava": "ya",
    "evam": "aur",
    "tatha": "aur",
    "turant": "abhi",
    "shighra": "jaldi",
    "keval": "sirf",
    "maatra": "sirf",
    "sampurna": "poora",
    "uchit": "sahi",
    "anuchit": "galat",
    "krodhit": "gussa",
    "prasann": "khush",
    "dukhit": "udaas",
    "mahila": "ladki",
    "mahilaon": "ladkiyon",
    "purush": "aadmi",
    "vyakti": "banda",
    "murkh": "bewakoof",
    "moorkh": "bewakoof",
    "shant": "shaant",
    "samapt": "khatam",
    "shuruaat": "start",
    "antim": "last",
    "pratham": "pehla",
    "prapt": "haasil",
    "pradaan": "dena",
    "niyukti": "hiring",
    "parichay": "intro",
    "uddeshya": "maqsad",
    "parinam": "result",
    "khatarnak": "dangerous",
    "narak": "hell",
    "diwaliya": "bankrupt",
    "utpatti": "origin",
    "virasat": "legacy",
    "salah": "advice",
    "panga": "panga",
    "vaada": "promise",
    "garima": "respect",
    "apmaan": "insult",
    "shandar": "awesome",
    "badhiya": "badiya",
    "spasht": "clear",
    "spashtata": "clarity",
    "vyavastha": "arrange",
    "sthapit": "fix",
    "suchana": "news",
    "suchit": "inform",
    "bhojan": "khana",
    "anand": "enjoy",
    "imarat": "building",
    "samarthan": "support",
    "samarpan": "surrender",
    "aasha": "umeed",
    "baithak": "meeting",
    "golibari": "firing",
    "tainat": "deploy",
    "maarpeet": "pitai",
    "honth": "lips",
    "hothon": "lips",
    "khun": "khoon",
    "khoon": "khoon",
    "aavashyakta": "zaroorat",
    "bhagya": "kismat",
    "swayam": "khud",
    "uphaar": "gift",
    "adbhut": "kamaal",
    "priye": "dear",
}

_EN_IDIOM_PRE: list[tuple[re.Pattern[str], str]] = [
    (re.compile(r"\bnot\s+gonna\s+make\s+it\b|\bnot\s+going\s+to\s+make\s+it\b", re.I), "cannot survive this"),
    (re.compile(r"\byou(?:'re|\s+are)\s+gonna\s+make\s+it\b", re.I), "you will survive"),
    (re.compile(r"\bfinna\b", re.I), "going to"),
    (re.compile(r"^yeah([,.\s])", re.I | re.M), r"yes\1"),
    (re.compile(r"\bwork(?:ing)?\s+on\s+(?:my|your|his|her|their)\s+nerves\b", re.I), "irritating me a lot"),
    (re.compile(r"\bgetting\s+a\s+raise\b", re.I), "getting a salary increase"),
    (re.compile(r"\bhazard\s+pay\b", re.I), "extra risk money"),
    (re.compile(r"\brais(?:e|ed)\s+(him|her|me|you|them)\s+to\s+see\s+race\b", re.I), r"brought \1 up to judge skin color"),
    (re.compile(r"\bin\s+person\b", re.I), "face to face"),
    (re.compile(r"\b(?:you\s+were|being)\s+roughed\s+up\b", re.I), "you were beaten up"),
    (re.compile(r"\bmess(?:ing)?\s+with\b", re.I), "troubling"),
    (re.compile(r"\bpissed\s+off\b", re.I), "very angry"),
    (re.compile(r"\bfreak(?:ing)?\s+out\b", re.I), "panicking"),
    (re.compile(r"\bchill\s+out\b", re.I), "relax"),
    (re.compile(r"\bhang\s+on\b", re.I), "wait a second"),
    (re.compile(r"\bgive\s+me\s+a\s+break\b", re.I), "leave it alone"),
]

_WORD_RE = re.compile(r"\b(" + "|".join(sorted(_WORD_REPLACES.keys(), key=len, reverse=True)) + r")\b", re.I)


def devanagari_to_hinglish(text: str) -> str:
    """Best-effort offline Devanagari -> Hinglish Roman transliterator fallback."""
    out: list[str] = []
    n = len(text)
    i = 0
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if nxt == "़" and (ch + nxt) in _DEV_CONSONANTS:
            cons = _DEV_CONSONANTS[ch + nxt]
            i += 1
            nxt = text[i + 1] if i + 1 < n else ""
            if nxt == "्":
                out.append(cons)
                i += 2
                continue
            if nxt in _DEV_MATRAS:
                out.append(cons + _DEV_MATRAS[nxt])
                i += 2
                continue
            out.append(cons + ("a" if nxt and ("\u0900" <= nxt <= "\u097f") else ""))
            i += 1
            continue
        if ch in _DEV_CONSONANTS:
            cons = _DEV_CONSONANTS[ch]
            if nxt == "्":
                out.append(cons)
                i += 2
                continue
            if nxt in _DEV_MATRAS:
                out.append(cons + _DEV_MATRAS[nxt])
                i += 2
                continue
            out.append(cons + ("a" if nxt and ("\u0900" <= nxt <= "\u097f") else ""))
        elif ch in _DEV_VOWELS:
            out.append(_DEV_VOWELS[ch])
        elif ch in _DEV_MATRAS:
            out.append(_DEV_MATRAS[ch])
        elif ch == "।":
            out.append(".")
        else:
            out.append(ch)
        i += 1
    return "".join(out)


def to_natural_hinglish(text: str) -> str:
    """Convert formal/Shuddh transliterated Hindi into natural spoken chat-style Hinglish."""
    s = TAG_RE.sub("", text).strip().strip("'\"")
    s = re.sub(r"\s+", " ", s)
    s = _WORD_RE.sub(lambda m: _WORD_REPLACES.get(m.group(0).lower(), m.group(0)), s)
    for pat, repl in _PHRASE_REPLACES:
        s = pat.sub(repl, s)
    # Remove awkward duplicate spaces/punctuation & capitalize first letter
    s = re.sub(r"\s+([,.!?])", r"\1", s).strip()
    if s and s[0].isalpha():
        s = s[0].upper() + s[1:]
    return s


def _find_ffmpeg() -> str | None:
    found = shutil.which("ffmpeg")
    if found:
        return found
    local_app = os.environ.get("LOCALAPPDATA", "")
    if local_app:
        winget_link = Path(local_app) / "Microsoft" / "WinGet" / "Links" / "ffmpeg.exe"
        if winget_link.exists():
            return str(winget_link)
        pkgs = Path(local_app) / "Microsoft" / "WinGet" / "Packages"
        if pkgs.exists():
            for match in pkgs.glob("*FFmpeg*/**/ffmpeg.exe"):
                return str(match)
    return None


def _read_text_auto(path: Path) -> str:
    raw = path.read_bytes()
    for enc in ("utf-8-sig", "utf-8", "cp1252", "latin-1"):
        try:
            return raw.decode(enc)
        except Exception:
            continue
    return raw.decode("utf-8", errors="replace")


def find_or_extract_srt(video_path: str) -> Path | None:
    """Locate exact adjacent subtitle file or extract the first subtitle track via ffmpeg."""
    vp = Path(video_path)
    parent = vp.parent
    stem_low = vp.stem.lower()

    for ext in (".en.srt", ".eng.srt", ".srt"):
        cand = parent / f"{vp.stem}{ext}"
        if cand.exists() and cand.stat().st_size > 20:
            return cand

    # Strict prefix match (full movie stem) so neighboring movies' .srt never leaks across files!
    for f in parent.glob("*.srt"):
        fn = f.stem.lower()
        if fn.startswith(stem_low) and not fn.endswith(".hi") and not fn.endswith(".hinglish"):
            return f

    ffmpeg = _find_ffmpeg()
    subs_dir = Path(r"D:\CineFlow_Subs") if Path("D:\\").exists() else (Path(__file__).resolve().parent / "subs_cache")
    subs_dir.mkdir(parents=True, exist_ok=True)

    for ext in (".en.vtt", ".vtt", ".en.ass", ".ass", ".ssa"):
        cand = parent / f"{vp.stem}{ext}"
        if cand.exists() and cand.stat().st_size > 20 and ffmpeg:
            conv = subs_dir / f"{vp.stem}.extracted.srt"
            try:
                subprocess.run(
                    [ffmpeg, "-y", "-v", "error", "-i", str(cand), "-c:s", "srt", str(conv)],
                    creationflags=NO_WINDOW,
                    check=True,
                    timeout=20,
                )
                if conv.exists() and conv.stat().st_size > 20:
                    return conv
            except Exception:
                pass

    if ffmpeg:
        extracted = subs_dir / f"{vp.stem}.extracted.srt"
        if not extracted.exists():
            legacy = parent / f"{vp.stem}.extracted.srt"
            if legacy.exists() and legacy.stat().st_size > 20:
                return legacy
        if extracted.exists() and extracted.stat().st_size > 20:
            return extracted
        try:
            subprocess.run(
                [ffmpeg, "-y", "-v", "error", "-i", str(vp), "-map", "0:s:0", "-c:s", "srt", str(extracted)],
                creationflags=NO_WINDOW,
                check=True,
                timeout=45,
            )
            if extracted.exists() and extracted.stat().st_size > 20:
                return extracted
        except Exception:
            pass
    return None


def _translate_batch_online(lines: list[str], mode: str = "hinglish") -> list[str] | None:
    """Translate short subtitle cues to Natural Hinglish or Hindi using translate.googleapis."""
    if not lines:
        return []
    pre_lines: list[str] = []
    for ln in lines:
        s = ln
        if mode == "hinglish":
            for pat, repl in _EN_IDIOM_PRE:
                s = pat.sub(repl, s)
        pre_lines.append(s)
    sep = f"\n{BATCH_SEP_TOKEN}\n"
    payload = sep.join(pre_lines)
    url = (
        "https://translate.googleapis.com/translate_a/single"
        "?client=gtx&sl=en&tl=hi&dt=t&dt=rm&q=" + urllib.parse.quote(payload)
    )
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=12) as resp:
        data = json.loads(resp.read().decode("utf-8"))

    rows = data[0] or []
    hi_text = "".join(seg[0] for seg in rows if seg and isinstance(seg, list) and len(seg) > 0 and seg[0])
    rm_text = "".join(seg[2] for seg in rows if seg and isinstance(seg, list) and len(seg) > 2 and seg[0] is None and seg[2])

    raw_text = rm_text if (mode == "hinglish" and rm_text.strip()) else hi_text
    parts = [p.strip() for p in raw_text.split(BATCH_SEP_TOKEN)]

    if mode == "hinglish" and not rm_text.strip() and len(parts) == len(lines):
        parts = [devanagari_to_hinglish(p) for p in parts]

    if len(parts) == len(lines):
        out: list[str] = []
        for p, orig in zip(parts, lines):
            val = p if p else orig
            if mode == "hinglish":
                val = to_natural_hinglish(val) or orig
            out.append(val)
        return out
    return None


def translate_lines_batch(lines: list[str], mode: str = "hinglish") -> tuple[list[str], bool]:
    """Translate a list of cues cleanly, falling back per line only if needed."""
    try:
        res = _translate_batch_online(lines, mode=mode)
        if res:
            return res, True
    except Exception:
        pass

    out: list[str] = []
    any_online = False
    for line in lines:
        try:
            single = _translate_batch_online([line], mode=mode)
            if single:
                out.append(single[0])
                any_online = True
                continue
        except Exception:
            pass
        out.append(line)
    return out, any_online


def translate_srt_to_target(
    srt_path: Path,
    mode: str = "hinglish",
    out_path: Path | None = None,
    progress_cb: Callable[[int, int], None] | None = None,
) -> tuple[Path, bool]:
    """Translate an .srt subtitle file from English to Natural Hinglish or Hindi concurrently."""
    text = _read_text_auto(srt_path)
    blocks = SRT_BLOCK_RE.findall(text)
    if not blocks:
        raise RuntimeError("No valid SRT subtitle cues found.")

    clean_cues = [
        TAG_RE.sub("", body).replace("\r\n", " ").replace("\n", " ").strip() or "..."
        for _, _, body in blocks
    ]
    batch_size = 24
    chunks = [clean_cues[i:i + batch_size] for i in range(0, len(clean_cues), batch_size)]

    results: list[list[str]] = [[] for _ in chunks]
    used_online = False
    completed = 0

    def _work(idx: int) -> tuple[int, list[str], bool]:
        translated, ok = translate_lines_batch(chunks[idx], mode=mode)
        return idx, translated, ok

    with ThreadPoolExecutor(max_workers=6) as pool:
        for idx, translated_chunk, ok in pool.map(_work, range(len(chunks))):
            results[idx] = translated_chunk
            if ok:
                used_online = True
            completed += len(chunks[idx])
            if progress_cb:
                progress_cb(min(completed, len(clean_cues)), len(clean_cues))

    translated_cues = [line for sub in results for line in sub]
    suffix = ".hinglish.srt" if mode == "hinglish" else ".hi.srt"
    clean_stem = re.sub(r"\.(extracted|en|eng)$", "", srt_path.stem, flags=re.IGNORECASE)
    subs_dir = Path(r"D:\CineFlow_Subs") if Path("D:\\").exists() else (Path(__file__).resolve().parent / "subs_cache")
    subs_dir.mkdir(parents=True, exist_ok=True)
    target = out_path or (subs_dir / f"{clean_stem}{suffix}")

    out_lines: list[str] = []
    for i, ((_, ts, _), body_tr) in enumerate(zip(blocks, translated_cues), start=1):
        out_lines.append(f"{i}\n{ts.strip()}\n{body_tr.strip()}\n")
    target.write_text("\n".join(out_lines), encoding="utf-8")
    return target, used_online


def translate_srt_to_hindi(
    srt_path: Path,
    out_path: Path | None = None,
    progress_cb: Callable[[int, int], None] | None = None,
) -> tuple[Path, bool]:
    """Backwards-compatible helper (defaults to Natural Hinglish when called directly)."""
    return translate_srt_to_target(srt_path, mode="hindi", out_path=out_path, progress_cb=progress_cb)


def _clean_movie_title_year(video_path: str) -> tuple[str, int | None]:
    stem = Path(video_path).stem
    stem = re.sub(r"^\d{1,2}[\.\-\s]+(?=[A-Za-z])", "", stem)
    ym = re.search(r"\b(19\d{2}|20\d{2})\b", stem)
    year = int(ym.group(1)) if ym else None
    if ym:
        stem = stem[:ym.start()]
    stem = re.sub(
        r"\b(720p|1080p|2160p|4k|web-?dl|bluray|brrip|hdrip|x264|x265|hevc|hindi|english|esub|dual)\b.*",
        "",
        stem,
        flags=re.I,
    )
    title = re.sub(r"[\._\(\)\[\]]+", " ", stem).strip(" -_")
    return title, year


def fetch_online_english_srt(video_path: str, out_srt: Path) -> bool:
    """Fast (~2-5s) studio English .srt lookup via IMDb + YIFY Subtitles."""
    try:
        title, year = _clean_movie_title_year(video_path)
        if not title or len(title) < 2:
            return False
        first_ch = re.sub(r"[^a-z0-9]", "", title.lower())[:1] or "a"
        q = urllib.parse.quote(f"{title} {year}" if year else title)
        imdb_url = f"https://v3.sg.media-imdb.com/suggestion/{first_ch}/{q}.json"
        req = urllib.request.Request(imdb_url, headers={"User-Agent": "Mozilla/5.0"})
        data = json.loads(urllib.request.urlopen(req, timeout=6).read().decode("utf-8"))
        cands = [x for x in data.get("d", []) if str(x.get("id", "")).startswith("tt")]
        if not cands:
            return False
        if year:
            exact = [x for x in cands if x.get("y") and abs(int(x["y"]) - year) <= 1]
            if exact:
                cands = exact
        tt_id = cands[0]["id"]

        page_url = f"https://yifysubtitles.ch/movie-imdb/{tt_id}"
        html = urllib.request.urlopen(
            urllib.request.Request(page_url, headers={"User-Agent": "Mozilla/5.0"}),
            timeout=8,
        ).read().decode("utf-8", errors="replace")
        all_links = re.findall(r'href="(/subtitles/[^"]+)"', html, re.I)
        eng = [
            l for l in all_links
            if re.search(r"-\d{4}-english-yify-", l, re.I) or "-english-yify-" in l.lower()
        ]
        pure = [
            l for l in eng
            if not re.search(r"-(dutch|french|spanish|arabic|german|italian|portuguese)-english-", l, re.I)
        ]
        pick = (pure or eng)[0] if (pure or eng) else None
        if not pick:
            return False

        sub_page = "https://yifysubtitles.ch" + pick
        p_html = urllib.request.urlopen(
            urllib.request.Request(sub_page, headers={"User-Agent": "Mozilla/5.0"}),
            timeout=8,
        ).read().decode("utf-8", errors="replace")
        zips = re.findall(r'href="([^"]+\.zip)"', p_html, re.I)
        if not zips:
            return False
        zurl = zips[0] if zips[0].startswith("http") else "https://yifysubtitles.ch" + zips[0]
        raw = urllib.request.urlopen(
            urllib.request.Request(zurl, headers={"User-Agent": "Mozilla/5.0", "Referer": sub_page}),
            timeout=10,
        ).read()
        with zipfile.ZipFile(io.BytesIO(raw)) as zf:
            srt_names = [n for n in zf.namelist() if n.lower().endswith(".srt")]
            if not srt_names:
                return False
            out_srt.write_bytes(zf.read(srt_names[0]))
            return out_srt.exists() and out_srt.stat().st_size > 100
    except Exception:
        return False


def build_speech_clips(audio, sr: int = 16000) -> list[dict[str, float]]:
    """Fast NumPy RMS energy detector returning <=27s clip intervals for BatchedInferencePipeline."""
    import numpy as np

    win = sr // 2
    n = len(audio) // win
    if n == 0:
        return [{"start": 0.0, "end": max(0.5, len(audio) / sr)}]
    frames = audio[: n * win].reshape(n, win)
    rms = np.sqrt(np.mean(frames * frames, axis=1))
    thresh = max(0.004, float(np.percentile(rms, 25)) * 1.4)
    active = rms > thresh
    clips: list[dict[str, float]] = []
    cur_start: float | None = None
    max_s = len(audio) / sr
    for i, on in enumerate(active):
        t = i * 0.5
        if on and cur_start is None:
            cur_start = max(0.0, t - 0.5)
        elif not on and cur_start is not None:
            end_t = min(max_s, t + 0.5)
            if end_t - cur_start >= 0.8:
                if clips and (cur_start - clips[-1]["end"] <= 1.2) and (end_t - clips[-1]["start"] <= 26.0):
                    clips[-1]["end"] = end_t
                else:
                    # Strictly split any interval longer than 26s
                    s0 = cur_start
                    while s0 < end_t:
                        e0 = min(end_t, s0 + 26.0)
                        clips.append({"start": s0, "end": e0})
                        s0 = e0
            cur_start = None
    if cur_start is not None:
        s0 = cur_start
        while s0 < max_s:
            e0 = min(max_s, s0 + 26.0)
            clips.append({"start": s0, "end": e0})
            s0 = e0
    return clips or [{"start": 0.0, "end": min(26.0, max_s)}]


def extract_full_audio_wav(video_path: str, audio_idx: int, wav_path: Path) -> bool:
    ffmpeg = _find_ffmpeg()
    if not ffmpeg:
        return False
    subprocess.run(
        [
            ffmpeg, "-y", "-v", "error",
            "-i", video_path,
            "-map", f"0:a:{audio_idx}",
            "-ar", "16000", "-ac", "1",
            str(wav_path),
        ],
        creationflags=NO_WINDOW,
        check=True,
        timeout=120,
    )
    return wav_path.exists() and wav_path.stat().st_size > 1000


_WHISPER_EN_MODEL = None
_WHISPER_LOCK = threading.Lock()


def _find_ffprobe() -> str | None:
    found = shutil.which("ffprobe")
    if found:
        return found
    ff = _find_ffmpeg()
    if ff:
        cand = Path(ff).with_name("ffprobe.exe")
        if cand.exists():
            return str(cand)
    return None


def _fmt_srt_ts(sec: float) -> str:
    ms_total = max(0, int(round(sec * 1000)))
    hrs, rem = divmod(ms_total, 3_600_000)
    mins, rem = divmod(rem, 60_000)
    secs, ms = divmod(rem, 1000)
    return f"{hrs:02d}:{mins:02d}:{secs:02d},{ms:03d}"


def _probe_audio_for_speech(video_path: str) -> tuple[int | None, float]:
    """Return (0-based audio-stream index preferring English, duration seconds)."""
    ffprobe = _find_ffprobe()
    if not ffprobe:
        return None, 0.0
    try:
        res = subprocess.run(
            [
                ffprobe, "-v", "error", "-show_entries",
                "format=duration:stream=index,codec_type:stream_tags=language",
                "-of", "json", video_path,
            ],
            capture_output=True,
            text=True,
            creationflags=NO_WINDOW,
            timeout=15,
        )
        data = json.loads(res.stdout or "{}")
    except Exception:
        return None, 0.0

    dur = 0.0
    try:
        dur = float((data.get("format") or {}).get("duration") or 0.0)
    except Exception:
        pass

    audio_streams = [s for s in (data.get("streams") or []) if s.get("codec_type") == "audio"]
    if not audio_streams:
        return None, dur

    for idx, s in enumerate(audio_streams):
        lang = str((s.get("tags") or {}).get("language") or "").lower()
        if lang in ("en", "eng", "english"):
            return idx, dur

    # If single track or undetermined language, allow English tiny.en only if not strictly non-English
    first_lang = str((audio_streams[0].get("tags") or {}).get("language") or "").lower()
    if first_lang in ("", "und"):
        return 0, dur
    return None, dur


def _get_whisper_en():
    global _WHISPER_EN_MODEL
    with _WHISPER_LOCK:
        if _WHISPER_EN_MODEL is not None:
            return _WHISPER_EN_MODEL
        os.environ["HF_HUB_DISABLE_SYMLINKS_WARNING"] = "1"
        from faster_whisper import WhisperModel
        try:
            _WHISPER_EN_MODEL = WhisperModel(
                "tiny.en", device="cpu", compute_type="int8", cpu_threads=8, local_files_only=True
            )
        except Exception:
            _WHISPER_EN_MODEL = WhisperModel(
                "tiny.en", device="cpu", compute_type="int8", cpu_threads=8
            )
        return _WHISPER_EN_MODEL


def _transcribe_audio_slice_to_hinglish(
    video_path: str, audio_idx: int, start_sec: float, chunk_sec: float
) -> list[tuple[float, float, str]]:
    ffmpeg = _find_ffmpeg()
    if not ffmpeg:
        return []
    import numpy as np

    with tempfile.TemporaryDirectory() as td:
        wav_path = Path(td) / "slice.wav"
        subprocess.run(
            [
                ffmpeg, "-y", "-v", "error",
                "-ss", f"{max(0.0, start_sec):.2f}",
                "-t", f"{chunk_sec:.2f}",
                "-i", video_path,
                "-map", f"0:a:{audio_idx}",
                "-ar", "16000", "-ac", "1", str(wav_path),
            ],
            creationflags=NO_WINDOW,
            check=True,
            timeout=30,
        )
        if not wav_path.exists() or wav_path.stat().st_size < 1000:
            return []
        with wave.open(str(wav_path), "rb") as wf:
            pcm = wf.readframes(wf.getnframes())
        if not pcm:
            return []
        audio = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0

    model = _get_whisper_en()
    segments, _ = model.transcribe(
        audio, language="en", beam_size=1, vad_filter=False, condition_on_previous_text=False
    )
    raw_cues = [(max(0.0, start_sec + s.start), max(0.0, start_sec + s.end), s.text.strip()) for s in segments if s.text.strip()]
    if not raw_cues:
        return []

    texts = [c[2] for c in raw_cues]
    translated: list[str] = []
    for i in range(0, len(texts), 24):
        chunk_tr, _ = translate_lines_batch(texts[i:i + 24], mode="hinglish")
        translated.extend(chunk_tr)

    return [(st, en, tr) for (st, en, _), tr in zip(raw_cues, translated)]


def _write_srt_cues(out_path: Path, cues: list[tuple[float, float, str]]) -> None:
    ordered = sorted(cues, key=lambda x: x[0])
    blocks = [
        f"{i}\n{_fmt_srt_ts(st)} --> {_fmt_srt_ts(en)}\n{txt.strip()}\n"
        for i, (st, en, txt) in enumerate(ordered, start=1)
        if txt.strip()
    ]
    out_path.write_text("\n".join(blocks), encoding="utf-8")


def generate_hinglish_from_audio_progressive(
    video_path: str,
    out_path: Path,
    start_pos: float,
    on_chunk_ready: Callable[[str, bool], None],
    cancel_event: threading.Event | None = None,
) -> bool:
    """Transcribe English audio with Whisper tiny.en and emit Hinglish SRT progressively."""
    audio_idx, total_dur = _probe_audio_for_speech(video_path)
    if audio_idx is None:
        return False

    win_len = 180.0
    first_start = max(0.0, start_pos - 4.0)
    all_cues: list[tuple[float, float, str]] = []

    first_cues = _transcribe_audio_slice_to_hinglish(video_path, audio_idx, first_start, win_len)
    if cancel_event and cancel_event.is_set():
        return False
    if first_cues:
        all_cues.extend(first_cues)
        _write_srt_cues(out_path, all_cues)
        on_chunk_ready(str(out_path), True)

    if total_dur <= 0:
        total_dur = first_start + win_len

    # Fill remaining timeline windows in background
    cur = 0.0
    while cur < total_dur:
        if cancel_event and cancel_event.is_set():
            return bool(all_cues)
        end = min(total_dur, cur + win_len)
        # Skip window covered by first_start..first_start+win_len
        if cur >= first_start - 1.0 and end <= first_start + win_len + 1.0:
            cur += win_len
            continue
        more = _transcribe_audio_slice_to_hinglish(video_path, audio_idx, cur, win_len)
        if more:
            all_cues.extend(more)
            _write_srt_cues(out_path, all_cues)
            on_chunk_ready(str(out_path), False)
        cur += win_len

    return bool(all_cues)
