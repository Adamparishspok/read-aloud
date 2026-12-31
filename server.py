#!/usr/bin/env python3
"""Read Aloud: paste text or markdown, hear it in a VoiceStudio voice.

Run:  python3 server.py   (then it opens http://127.0.0.1:4777)
"""
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import wave
from html.parser import HTMLParser
import urllib.error
import urllib.parse
import urllib.request
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOST, PORT = "127.0.0.1", int(os.environ.get("READ_ALOUD_PORT") or 4777)
BACKEND = os.environ.get("VOICESTUDIO_URL", "http://127.0.0.1:3900").rstrip("/")
FAST_ENGINE = "kittentts"    # preset voices, quicker than playback
FAST_NAMES = {"expr-voice-2-m": "Jasper", "expr-voice-2-f": "Bella", "expr-voice-3-m": "Bruno", "expr-voice-3-f": "Luna",
              "expr-voice-4-m": "Hugo", "expr-voice-4-f": "Rosie", "expr-voice-5-m": "Leo", "expr-voice-5-f": "Kiki"}
CLONE_ENGINES = ("voxcpm2", "omnivoice")   # your saved voices, slower: the first of these that is installed
HERE = Path(__file__).parent
# VoiceStudio's command line tool, which ships inside its app.
CLI = os.environ.get("VOICESTUDIO_CLI") or shutil.which("voicestudio") or next(
    (str(p) for p in (Path.home() / ".local/bin/voicestudio",
                      Path("/Applications/VoiceStudio.app/Contents/Resources/cli/voicestudio"),
                      Path.home() / "Applications/VoiceStudio.app/Contents/Resources/cli/voicestudio") if p.exists()), "")
# Documents you started reading, with your place in each.
DATA = Path(os.environ.get("READ_ALOUD_DATA") or Path.home() / "Library/Application Support/Read Aloud")
DOCS = DATA / "documents.json"
DOCS_LOCK = threading.Lock()
# Clips that were already made, so a second listen does not make them again.
CLIPS = DATA / "clips"
CLIPS_LIMIT = 4 * 1024 ** 3   # bytes; the clips used longest ago go first
CLIP_LOCKS, CLIP_GUARD = {}, threading.Lock()
# Documents whose voice is made ahead of time, so they are ready when you come back.
# Document id -> {"voice", "parts", "at"}. The one asked for last is made first.
JOBS_FILE = DATA / "prepare.json"
JOBS, JOBS_LOCK = {}, threading.Condition()
FAILED = {}   # clips the engine would not make, so one bad part does not hold up the rest
START_LOCK = threading.Lock()
# What a voice says when it is previewed. These clips are made when no document is waiting, so a preview plays at once.
SAMPLE = "Here is how this voice sounds when it reads your text aloud."
PREVIEWS = []   # voice ids


class Down(RuntimeError):
    """VoiceStudio is not running."""


class Busy(RuntimeError):
    """VoiceStudio is making something else and will not take more for now."""


class Turns:
    """One clip is made at a time. A clip someone is waiting to hear goes before clips made ahead."""

    def __init__(self):
        self.cond, self.busy, self.listeners = threading.Condition(), False, 0

    def take(self, urgent):
        with self.cond:
            self.listeners += urgent
            while self.busy or (self.listeners and not urgent):
                self.cond.wait()
            self.listeners -= urgent
            self.busy = True

    def give(self):
        with self.cond:
            self.busy = False
            self.cond.notify_all()


TURNS = Turns()


def load_documents():
    try:
        docs = json.loads(DOCS.read_text("utf-8"))
        return docs if isinstance(docs, list) else []
    except (OSError, ValueError):
        return []


def save_documents(docs):
    if not isinstance(docs, list):
        raise RuntimeError("documents must be a list")
    with DOCS_LOCK:
        DATA.mkdir(parents=True, exist_ok=True)
        tmp = DOCS.with_suffix(".tmp")
        tmp.write_text(json.dumps(docs), "utf-8")
        os.replace(tmp, DOCS)   # the old file stays whole if this is interrupted
    keep = {d.get("id") for d in docs if isinstance(d, dict) and not d.get("archived")}
    with JOBS_LOCK:   # nothing more is made for documents that were archived or deleted
        gone = [k for k in JOBS if k not in keep]
        for k in gone:
            del JOBS[k]
        if gone:
            save_jobs()


def backend(path, payload=None, timeout=600):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(BACKEND + path, data=data,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as res:
            return res.read()
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "replace")
        if e.code == 429:
            raise Busy("VoiceStudio is busy with something else. Try again in a moment.")
        try:
            err = json.loads(body)
            msg = err.get("error", {}).get("message") or err.get("detail") or body
        except ValueError:
            msg = body
        raise RuntimeError(str(msg))
    except urllib.error.URLError as e:
        if isinstance(e.reason, ConnectionRefusedError):
            raise Down("VoiceStudio is not responding. Open the VoiceStudio app and try again.")
        raise RuntimeError("VoiceStudio took too long to answer.")
    except OSError:
        raise RuntimeError("VoiceStudio took too long to answer.")


def ensure_backend():
    """Starts VoiceStudio in the background if it is not running. It closes itself after a while unused."""
    with START_LOCK:
        try:
            backend("/engines/tts", timeout=5)
            return
        except Exception:
            pass
        if not CLI:
            return
        try:   # asking the CLI for something is what starts it; "status" alone does not
            subprocess.run([CLI, "--json", "voices", "list"], capture_output=True, timeout=120)
        except Exception:
            pass


def list_voices():
    fast, saved, clone = [], [], CLONE_ENGINES[0]
    ensure_backend()   # without it running, the fast voices would be missing from the list
    try:
        engines = json.loads(backend("/engines/tts", timeout=60))
        engines = engines.get("backends", engines) if isinstance(engines, dict) else engines
        ready = {e.get("id") for e in engines if e.get("available")}
        clone = next((e for e in CLONE_ENGINES if e in ready), clone)
        kitten = next(e for e in engines if e.get("id") == FAST_ENGINE)
        if kitten.get("available"):
            for v in kitten.get("preset_voices") or []:
                fast.append({"id": f"{FAST_ENGINE}|{v}", "name": FAST_NAMES.get(v, v)})
    except Exception:
        pass
    if not CLI:
        raise RuntimeError("VoiceStudio is not installed.")
    out = subprocess.run([CLI, "--json", "voices", "list"],
                         capture_output=True, text=True, timeout=120)
    if out.returncode == 0:
        # VoiceStudio's own demo voice introduces itself out loud, so it is left out.
        saved = [{"id": f"{clone}|{v['id']}", "name": v["name"]}
                 for v in json.loads(out.stdout) if str(v.get("is_demo") or 0) != "1"]
    if not fast and not saved:
        raise RuntimeError("No voices found. Is VoiceStudio running?")
    with JOBS_LOCK:
        PREVIEWS[:] = [v["id"] for v in fast + saved]
        JOBS_LOCK.notify_all()
    return {"fast": fast, "saved": saved, "sample": SAMPLE}


def prune_clips():
    try:
        files = sorted((f.stat().st_mtime, f.stat().st_size, f) for f in CLIPS.glob("*.wav"))
    except OSError:
        return
    total = sum(size for _, size, _ in files)
    for _, size, f in files:
        if total <= CLIPS_LIMIT:
            break
        try:
            f.unlink()
            total -= size
        except OSError:
            pass


def clip_path(text, voice):
    return CLIPS / (hashlib.sha256(f"{voice}\n{text}".encode()).hexdigest() + ".wav")


def known_voice(voice):
    engine, _, voice_id = voice.partition("|")
    return engine in (FAST_ENGINE, *CLONE_ENGINES) and bool(voice_id)


def synthesize(text, voice, urgent):
    engine, _, voice_id = voice.partition("|")
    payload = {"model": engine, "voice": voice_id, "input": text, "response_format": "wav", "denoise": False}
    TURNS.take(urgent)
    try:
        for attempt in range(40):
            try:
                return backend("/v1/audio/speech", payload)
            except Down:
                if attempt:
                    raise
                ensure_backend()
            except Busy:   # something else is using VoiceStudio: wait for it
                if attempt == 39:
                    raise
                time.sleep(3)
    finally:
        TURNS.give()


def speak(text, voice, urgent=True):
    """The clip for this text. urgent: someone is waiting to hear it, so it goes before clips made ahead."""
    if not known_voice(voice):
        raise RuntimeError("Unknown voice")
    path = clip_path(text, voice)
    with CLIP_GUARD:
        lock = CLIP_LOCKS.setdefault(path.name, threading.Lock())
    with lock:   # two requests for the same clip make it once
        try:
            data = path.read_bytes()
            os.utime(path)
            return data
        except OSError:
            pass
        data = synthesize(text, voice, urgent)
        try:
            CLIPS.mkdir(parents=True, exist_ok=True)
            tmp = path.with_suffix(".tmp")
            tmp.write_bytes(data)
            os.replace(tmp, path)
            if int.from_bytes(os.urandom(1), "big") < 8:
                threading.Thread(target=prune_clips, daemon=True).start()
        except OSError:
            pass
        return data


# ---------- making the voice ahead of time ----------
def load_jobs():
    try:
        jobs = json.loads(JOBS_FILE.read_text("utf-8"))
    except (OSError, ValueError):
        return
    if isinstance(jobs, dict):
        for doc_id, job in jobs.items():
            if (isinstance(job, dict) and isinstance(job.get("parts"), list) and job["parts"]
                    and known_voice(str(job.get("voice", ""))) and isinstance(job.get("at"), int)):
                JOBS[doc_id] = {"voice": job["voice"], "parts": [str(p) for p in job["parts"]], "at": job["at"]}


def save_jobs():
    """Call with JOBS_LOCK held. The list is kept so the work carries on after the app is reopened."""
    try:
        DATA.mkdir(parents=True, exist_ok=True)
        tmp = JOBS_FILE.with_suffix(".tmp")
        tmp.write_text(json.dumps(JOBS), "utf-8")
        os.replace(tmp, JOBS_FILE)
    except OSError:
        pass


def progress(doc_id):
    with JOBS_LOCK:
        job = JOBS.get(doc_id)
        if not job:
            return {"ready": 0, "total": 0}
        made = "".join("1" if clip_path(text, job["voice"]).exists() else "0" for text in job["parts"])
        return {"ready": made.count("1"), "total": len(made), "made": made, "voice": job["voice"]}


def made(voices, parts):
    """How many of these parts each voice has already been made for."""
    if not isinstance(voices, list) or not isinstance(parts, list) or len(voices) > 1000 or len(parts) > 20000:
        raise RuntimeError("Could not look that up")
    try:
        names = set(os.listdir(CLIPS))
    except OSError:
        names = set()
    counts = {str(v): sum(clip_path(str(p), str(v)).name in names for p in parts) for v in voices} if names else {}
    return {"total": len(parts), "counts": {v: n for v, n in counts.items() if n}}


def prepare(doc_id, voice, parts, at):
    """Asks for every clip of a document to be made in the background, starting at part `at`."""
    if not doc_id or not known_voice(voice) or not isinstance(parts, list) or len(parts) > 20000:
        raise RuntimeError("Could not prepare that document")
    parts = [str(p) for p in parts]
    try:
        at = min(max(0, int(at)), max(0, len(parts) - 1))
    except (TypeError, ValueError):
        at = 0
    job = {"voice": voice, "parts": parts, "at": at}
    with JOBS_LOCK:
        if not parts:
            if JOBS.pop(doc_id, None):
                save_jobs()
        elif JOBS.get(doc_id) != job or next(reversed(JOBS)) != doc_id:
            JOBS.pop(doc_id, None)
            JOBS[doc_id] = job   # last in the list is made first
            FAILED.clear()
            save_jobs()
            JOBS_LOCK.notify_all()
    return progress(doc_id)


def next_clip():
    """Call with JOBS_LOCK held. The newest document first, from the listener's place onwards, then previews."""
    for doc_id in reversed(list(JOBS)):
        job = JOBS[doc_id]
        parts, count = job["parts"], len(job["parts"])
        for k in range(count):
            text = parts[(job["at"] + k) % count]
            path = clip_path(text, job["voice"])
            if text.strip() and FAILED.get(path.name, 0) < 3 and not path.exists():
                return text, job["voice"]
    for voice in PREVIEWS:
        path = clip_path(SAMPLE, voice)
        if FAILED.get(path.name, 0) < 3 and not path.exists():
            return SAMPLE, voice
    return None


def make_ahead():
    """Runs for as long as the app does, making the clips that documents are waiting for."""
    pause = 0
    while True:
        with JOBS_LOCK:
            if pause:
                JOBS_LOCK.wait(pause)
            todo = next_clip()
            while not todo:
                JOBS_LOCK.wait()
                todo = next_clip()
        try:
            speak(*todo, urgent=False)
            pause = 0
        except Down:
            pause = min(300, (pause or 10) * 2)   # VoiceStudio would not start: try again later
        except Exception:
            name = clip_path(*todo).name
            FAILED[name] = FAILED.get(name, 0) + 1
            pause = 5


def find_tool(name):
    return shutil.which(name) or next(
        (p for p in (f"/opt/homebrew/bin/{name}", f"/usr/local/bin/{name}", f"/usr/bin/{name}") if os.path.exists(p)), None)


def export_audio(parts, voice, title, speed):
    """Joins the clips into one file in Downloads. Returns (path, speed used)."""
    if not isinstance(parts, list) or not parts:
        raise RuntimeError("Nothing to save")
    name = re.sub(r'[/\\:*?"<>|\x00-\x1f\s]+', " ", str(title or "Read Aloud")).strip()[:80] or "Read Aloud"
    folder = Path.home() / "Downloads"
    out, n = folder / f"{name}.m4a", 1
    while out.exists():
        n += 1
        out = folder / f"{name} {n}.m4a"
    with tempfile.TemporaryDirectory() as tmp:
        joined = os.path.join(tmp, "all.wav")
        with wave.open(joined, "wb") as w:
            for i, part in enumerate(parts):
                with wave.open(io.BytesIO(speak(str(part), voice))) as r:
                    if i == 0:
                        w.setparams(r.getparams())
                    w.writeframes(r.readframes(r.getnframes()))
        ffmpeg = find_tool("ffmpeg")
        try:
            speed = min(3.0, max(0.5, float(speed)))
        except (TypeError, ValueError):
            speed = 1.0
        if ffmpeg:
            cmd = [ffmpeg, "-y", "-loglevel", "error", "-i", joined]
            if abs(speed - 1) > 0.01:
                steps = [2.0, speed / 2] if speed > 2 else [speed]
                cmd += ["-filter:a", ",".join(f"atempo={x:.3f}" for x in steps)]
            cmd += ["-c:a", "aac", "-b:a", "64k", str(out)]
        else:
            speed = 1.0
            cmd = ["/usr/bin/afconvert", "-f", "m4af", "-d", "aac", "-b", "64000", joined, str(out)]
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        if done.returncode != 0 or not out.exists():
            raise RuntimeError("Could not write the audio file. " + (done.stderr or "").strip()[-200:])
    subprocess.run(["/usr/bin/open", "-R", str(out)], capture_output=True)
    return str(out), speed


# ---------- text from PDFs and web pages ----------
def tidy_pdf(text):
    """PDF text comes as hard-wrapped lines. This joins them back into paragraphs."""
    text = re.sub(r"(\w)-\n(\w)", r"\1\2", text.replace("\r", ""))
    lines = [l.strip() for l in text.split("\n")]
    lengths = sorted(len(l) for l in lines if l)
    if not lengths:
        return ""
    typical = lengths[len(lengths) // 2]
    out = []
    for i, line in enumerate(lines):
        out.append(line)
        nxt = lines[i + 1] if i + 1 < len(lines) else ""
        if not line or not nxt:
            continue
        short = len(line) < typical * 0.7
        if short and (line[-1] in ".!?:\"”" or not line[-1].islower()) or (short and nxt[0].isupper() and len(line) < 60):
            out.append("")   # end of a paragraph, or a heading
    return re.sub(r"\n{3,}", "\n\n", "\n".join(out)).strip()


def pdf_text(data):
    with tempfile.NamedTemporaryFile(suffix=".pdf") as f:
        f.write(data)
        f.flush()
        for app in (HERE.parent / "MacOS" / "Read Aloud", Path("/Applications/Read Aloud.app/Contents/MacOS/Read Aloud")):
            if app.exists():
                out = subprocess.run([str(app), "--pdf-text", f.name], capture_output=True, timeout=120)
                if out.returncode == 0:
                    return tidy_pdf(out.stdout.decode("utf-8", "replace"))
        try:
            from pypdf import PdfReader
            return tidy_pdf("\n\n".join(page.extract_text() or "" for page in PdfReader(f.name).pages))
        except Exception:
            raise RuntimeError("Could not read that PDF.")


class Article(HTMLParser):
    """Pulls the readable part of a web page out as markdown."""
    SKIP = {"script", "style", "noscript", "svg", "nav", "footer", "aside", "form", "button", "iframe",
            "select", "template", "figure", "dialog", "menu", "sup"}
    JUNK = {"nav", "navbar", "navigation", "menu", "sidebar", "footer", "comments", "share", "social", "related",
            "promo", "advert", "ad", "ads", "cookie", "breadcrumb", "breadcrumbs", "newsletter", "subscribe", "toc",
            "noprint", "navbox", "infobox", "reflist", "references", "mw-editsection", "hatnote", "catlinks",
            "mw-jump-link", "sr-only", "visually-hidden", "screen-reader-text", "vector-toc", "mw-portlet"}
    BLOCK = {"p", "div", "section", "article", "main", "ul", "ol", "li", "blockquote", "pre", "br", "hr",
             "h1", "h2", "h3", "h4", "h5", "h6", "dd", "dt", "header", "body", "tr", "td", "th", "table"}
    VOID = {"br", "hr", "img", "input", "meta", "link", "source", "wbr", "area", "base", "col", "embed", "track"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.blocks, self.buf = [], []
        self.skip = self.art = self.main = self.pre = self.quote = self.table = self.link = self.linked = 0
        self.kind, self.level = "p", 0
        self.title = self.og = ""
        self.in_title = False

    def flush(self):
        text = "".join(self.buf)
        linked, self.linked = self.linked, 0
        self.buf = []
        text = text.strip("\n") if self.pre else re.sub(r"\s+", " ", text).strip()
        if text:
            kind = "pre" if self.pre else self.kind
            if kind != "h" and linked >= len(text) * 0.8:
                return   # nothing but links: a menu
            if self.table and kind == "p" and len(text) < 80:
                return   # a cell of a data table
            self.blocks.append({"kind": kind, "level": self.level, "text": text, "quote": bool(self.quote),
                                "art": bool(self.art), "main": bool(self.main)})

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "meta" and a.get("property") == "og:title":
            self.og = a.get("content") or ""
        if tag == "title":
            self.in_title = True
        hidden = "hidden" in a or a.get("aria-hidden") == "true"
        if tag not in ("html", "body", "main", "article") and self.JUNK & set(((a.get("class") or "") + " " + (a.get("id") or "")).lower().split()):
            hidden = True
        if self.skip or tag in self.SKIP or (tag == "header" and not (self.art or self.main)) or (hidden and tag not in self.VOID):
            if tag not in self.VOID:
                self.skip += 1
            return
        if tag in self.BLOCK:
            self.flush()
        if tag == "article": self.art += 1
        elif tag == "a": self.link += 1
        elif tag == "table": self.table += 1
        elif tag == "main": self.main += 1
        elif tag == "pre": self.pre += 1
        elif tag == "blockquote": self.quote += 1
        elif tag == "li": self.kind = "li"
        elif tag in ("h1", "h2", "h3", "h4", "h5", "h6"): self.kind, self.level = "h", int(tag[1])

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False
        if self.skip:
            if tag not in self.VOID:
                self.skip -= 1
            return
        if tag in self.BLOCK:
            self.flush()
        if tag == "article": self.art = max(0, self.art - 1)
        elif tag == "a": self.link = max(0, self.link - 1)
        elif tag == "table": self.table = max(0, self.table - 1)
        elif tag == "main": self.main = max(0, self.main - 1)
        elif tag == "pre": self.pre = max(0, self.pre - 1)
        elif tag == "blockquote": self.quote = max(0, self.quote - 1)
        elif tag == "li" or tag in ("h1", "h2", "h3", "h4", "h5", "h6"): self.kind, self.level = "p", 0

    def handle_data(self, data):
        if self.in_title:
            self.title += data
        elif not self.skip:
            self.buf.append(data)
            if self.link:
                self.linked += len(data.strip())

    def markdown(self):
        self.flush()
        size = lambda bs: sum(len(b["text"]) for b in bs if b["kind"] == "p")
        chosen = self.blocks
        for key in ("art", "main"):
            part = [b for b in self.blocks if b[key]]
            if size(part) > 600:
                chosen = part
                break
        else:   # no clear article: drop short scraps such as menus and buttons
            chosen = [b for b in chosen if b["kind"] != "p" or len(b["text"]) > 60]
        h1 = next((b["text"] for b in chosen if b["kind"] == "h" and b["level"] == 1), "")
        title = re.sub(r"\s+", " ", self.og or h1 or self.title).strip()
        out = ["# " + title] if title else []
        # headings with nothing under them are left over from parts that were dropped
        chosen = [b for i, b in enumerate(chosen) if b["kind"] != "h" or (
            i + 1 < len(chosen) and (chosen[i + 1]["kind"] != "h" or chosen[i + 1]["level"] > b["level"]))]
        for b in chosen:
            t = b["text"]
            if b["kind"] == "h":
                if b["level"] == 1 and title and (t in title or title in t):
                    continue
                line = "#" * max(2, b["level"]) + " " + t
            elif b["kind"] == "li": line = "- " + t
            elif b["kind"] == "pre": line = "```\n" + t + "\n```"
            else: line = t
            out.append("> " + line if b["quote"] and b["kind"] != "pre" else line)
        return "\n\n".join(out)


def fetch_page(url):
    if not re.match(r"https?://", url, re.I):
        raise RuntimeError("That is not a web address.")
    # curl, because it trusts the same certificates as the rest of the Mac
    agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    with tempfile.NamedTemporaryFile() as f:
        got = subprocess.run(
            ["/usr/bin/curl", "-sSL", "--fail", "--compressed", "--max-time", "25", "--max-filesize", "12000000",
             "--proto", "=http,https", "--proto-redir", "=http,https", "-A", agent,
             "-H", "Accept: text/html,application/xhtml+xml,application/pdf,text/plain;q=0.9,*/*;q=0.5",
             "-o", f.name, "-w", "%{content_type}", "--", url],
            capture_output=True, text=True, timeout=40)
        if got.returncode == 22:
            raise RuntimeError("The site would not give that page. " + got.stderr.strip()[-40:])
        if got.returncode != 0:
            raise RuntimeError("Could not reach that page.")
        data = Path(f.name).read_bytes()
    ctype, _, rest = got.stdout.partition(";")
    ctype = ctype.strip().lower()
    found = re.search(r"charset=([\w-]+)", rest, re.I)
    charset = found.group(1) if found else "utf-8"
    if ctype == "application/pdf" or data[:5] == b"%PDF-":
        return pdf_text(data)
    try:
        text = data.decode(charset, "replace")
    except LookupError:
        text = data.decode("utf-8", "replace")
    if ctype in ("text/plain", "text/markdown"):
        return text
    page = Article()
    page.feed(text)
    md = page.markdown()
    if len(md) < 200:
        raise RuntimeError("Could not find an article on that page.")
    return md


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, status, body, ctype="application/json"):
        try:
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # the page stopped waiting for this clip

    def send_json(self, status, obj):
        self.send(status, json.dumps(obj).encode())

    def local(self):
        """Only this app's own page may call the API, not other sites open in a browser."""
        host = (self.headers.get("Host") or "").rsplit(":", 1)[0]
        origin = self.headers.get("Origin")
        ok = host in ("127.0.0.1", "localhost") and (not origin or origin == "http://" + self.headers.get("Host", ""))
        if not ok:
            self.send_json(403, {"error": "not allowed"})
        return ok

    def do_GET(self):
        if not self.local():
            return
        if self.path in ("/", "/index.html"):
            self.send(200, (HERE / "index.html").read_bytes(), "text/html; charset=utf-8")
        elif self.path == "/portraits.jpg":
            self.send(200, (HERE / "portraits.jpg").read_bytes(), "image/jpeg")
        elif self.path == "/favicon.ico":
            self.send(204, b"", "image/x-icon")
        elif self.path == "/api/documents":
            self.send_json(200, {"documents": load_documents()})
        elif self.path.startswith("/api/prepare?"):
            query = urllib.parse.parse_qs(self.path.partition("?")[2])
            self.send_json(200, progress((query.get("id") or [""])[0]))
        elif self.path == "/api/voices":
            try:
                self.send_json(200, list_voices())
            except Exception as e:
                self.send_json(502, {"error": str(e)})
        else:
            self.send_json(404, {"error": "not found"})

    def do_POST(self):
        if not self.local():
            return
        if self.path not in ("/api/speak", "/api/documents", "/api/export", "/api/fetch", "/api/pdf", "/api/prepare", "/api/made"):
            return self.send_json(404, {"error": "not found"})
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        if self.path == "/api/pdf":
            try:
                return self.send_json(200, {"text": pdf_text(body)})
            except Exception as e:
                return self.send_json(502, {"error": str(e)})
        try:
            data = json.loads(body or b"{}")
        except ValueError:
            return self.send_json(400, {"error": "bad JSON"})
        if self.path == "/api/fetch":
            try:
                return self.send_json(200, {"text": fetch_page(str(data.get("url", "")).strip())})
            except Exception as e:
                return self.send_json(502, {"error": str(e)})
        if self.path == "/api/prepare":
            try:
                return self.send_json(200, prepare(str(data.get("id", "")), str(data.get("voice", "")), data.get("parts"), data.get("at")))
            except Exception as e:
                return self.send_json(400, {"error": str(e)})
        if self.path == "/api/made":
            try:
                return self.send_json(200, made(data.get("voices"), data.get("parts")))
            except Exception as e:
                return self.send_json(400, {"error": str(e)})
        if self.path == "/api/export":
            try:
                path, speed = export_audio(data.get("parts"), str(data.get("voice", "")), data.get("title"), data.get("speed"))
                return self.send_json(200, {"path": path, "name": os.path.basename(path), "speed": speed})
            except Exception as e:
                return self.send_json(502, {"error": str(e)})
        if self.path == "/api/documents":
            try:
                save_documents(data.get("documents"))
                return self.send_json(200, {"ok": True})
            except Exception as e:
                return self.send_json(500, {"error": str(e)})
        text = str(data.get("text", "")).strip()
        voice = str(data.get("voice", "")).strip()
        if not text or not voice:
            return self.send_json(400, {"error": "text and voice are required"})
        try:
            clip = speak(text, voice)
            if data.get("store"):   # only make sure the clip exists
                return self.send_json(200, {"ok": True})
            self.send(200, clip, "audio/wav")
        except Exception as e:
            self.send_json(502, {"error": str(e)})


if __name__ == "__main__":
    url = f"http://{HOST}:{PORT}"
    try:
        server = ThreadingHTTPServer((HOST, PORT), Handler)
    except OSError:
        print(f"Already running at {url}")
        if not os.environ.get("READ_ALOUD_NO_OPEN"):
            webbrowser.open(url)
        raise SystemExit(0)
    threading.Thread(target=ensure_backend, daemon=True).start()
    threading.Thread(target=prune_clips, daemon=True).start()
    load_jobs()
    threading.Thread(target=make_ahead, daemon=True).start()
    print(f"Read Aloud is running at {url}  (Ctrl+C to quit)")
    if not os.environ.get("READ_ALOUD_NO_OPEN"):
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
