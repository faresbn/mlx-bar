#!/usr/bin/python3
# SPDX-License-Identifier: Apache-2.0
#
# A stand-in for `omlx serve` (oMLX 0.7.3), for mlx-bar's M5 tests (plan §7,
# §11 R29). Standard library only; installed by OmlxTestSupport.swift as
# engines/omlx/<folder>/bin/omlx.
#
# Configured by the environment only, exactly as OmlxEngine sets it:
#   OMLX_HOST, OMLX_PORT, OMLX_API_KEY, OMLX_BASE_PATH, OMLX_MODEL_DIR
#   (comma-separated), OMLX_HF_CACHE_ENABLED, HF_HUB_CACHE,
#   OMLX_SSD_CACHE_MAX_SIZE, HOME.
#
# What it does, as real oMLX does:
#   - writes $HOME/.omlx/bin/x at start (oMLX's cluster script)
#   - lists every folder with a config.json under each model dir, one level
#     (dir/model) or two (dir/publisher/model); a model's id is its folder
#     name. With OMLX_HF_CACHE_ENABLED anything but "false" it also reads the
#     Hugging Face cache (HF_HUB_CACHE, else $HOME/.cache/huggingface/hub),
#     as oMLX adds it by itself.
#   - pins live in $OMLX_BASE_PATH/model_settings.json; at start every pinned
#     model is loaded (preload_pinned_models)
#   - `Authorization: Bearer $OMLX_API_KEY` everywhere but /health, admin
#     routes included; 401 otherwise
#   - GET  /v1/models/status
#   - PUT  /admin/api/models/{id}/settings   (is_pinned, max_context_window)
#   - reads its memory ceiling from $OMLX_BASE_PATH/settings.json at start
#     (memory.memory_guard_tier, memory.memory_guard_custom_ceiling_gb in GiB)
#   - GET  /admin/api/global-settings        (effective_model_dirs)
#   - POST /admin/api/global-settings        applies a new ceiling (logged as
#     a `ceiling` event) and saves settings.json *with the key*, as real
#     oMLX does; mlx-bar must clear the key straight after (R2)
#   - POST /v1/models/{id}/load    blocks for load_delay; 409 while loading
#   - POST /v1/models/{id}/unload  409 while loading; else 202, aborts every
#     running request on that model at once, unloads after unload_delay
#   - POST /v1/embeddings          float or base64 (float32 LE), deterministic
#   - POST /v1/chat/completions    SSE ending with [DONE], or JSON; refuses a
#     prompt over the model's max_context_window (one token per word here)
#
# Behaviour switches: $OMLX_BASE_PATH/fake.json, read again on every request
# (start-time ones are read at start):
#   never_healthy, fail_pin, ignore_pin, ignore_ctx, fail_load,
#   wrong_source_path, no_path, stall, error_envelope (bool); extra_dir (a
#   folder added to effective_model_dirs); load_delay, unload_delay,
#   embed_delay, chunk_delay, first_delay (seconds); pieces, dims (ints);
#   alloc_mb (memory touched during each embedding batch).
#
# Events go to $OMLX_BASE_PATH/events.log, one line each, never a request's
# text or the key: start, preload, pin, ctx, ceiling, global-settings-post,
# load-start, loaded,
# load-failed, load-409, unload, unload-409, unloaded, abort, request, done,
# too-long, autoload, client-gone. Each start's effective configuration is
# appended to starts.jsonl; the exact bytes of each answer go to sent/<n>.bin.

import base64
import hashlib
import json
import os
import re
import socket
import struct
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE = os.environ.get("OMLX_BASE_PATH", ".")
KEY = os.environ.get("OMLX_API_KEY")
HOST = os.environ.get("OMLX_HOST", "127.0.0.1")
PORT = int(os.environ.get("OMLX_PORT", "0"))
LOCK = threading.RLock()
COUNTER = [0]
SETTINGS_FILE = os.path.join(BASE, "model_settings.json")

MODELS = {}       # id -> dict(path, type, loaded, loading, pinned, ctx)
ACTIVE = {}       # id -> list of request records {"aborted": bool}
GLOBAL = {}


def event(text):
    with LOCK:
        with open(os.path.join(BASE, "events.log"), "a") as f:
            f.write(text + "\n")


def opts():
    try:
        with open(os.path.join(BASE, "fake.json")) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_sent(data):
    with LOCK:
        COUNTER[0] += 1
        n = COUNTER[0]
    d = os.path.join(BASE, "sent")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "%d-%04d.bin" % (os.getpid(), n))
    with open(path + ".tmp", "wb") as f:
        f.write(data)
    os.replace(path + ".tmp", path)


def read_settings():
    try:
        with open(SETTINGS_FILE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def write_settings():
    root = read_settings()
    models = root.setdefault("models", {})
    for mid, m in MODELS.items():
        entry = models.setdefault(mid, {})
        entry["is_pinned"] = m["pinned"]
        if m["ctx"] is not None:
            entry["max_context_window"] = m["ctx"]
    with open(SETTINGS_FILE + ".tmp", "w") as f:
        json.dump(root, f, indent=2, sort_keys=True)
    os.replace(SETTINGS_FILE + ".tmp", SETTINGS_FILE)


def model_type(folder):
    try:
        with open(os.path.join(folder, "config.json")) as f:
            return json.load(f).get("fake_model_type", "llm")
    except (OSError, ValueError):
        return "llm"


def add_model(mid, folder):
    if mid in MODELS:
        return
    MODELS[mid] = {"path": os.path.abspath(folder), "type": model_type(folder), "loaded": False,
                   "loading": False, "pinned": False, "ctx": None}
    ACTIVE[mid] = []


def discover(dirs, hf_cache):
    for d in dirs:
        if not os.path.isdir(d):
            continue
        for child in sorted(os.listdir(d)):
            c = os.path.join(d, child)
            if not os.path.isdir(c):
                continue
            if os.path.exists(os.path.join(c, "config.json")):
                add_model(child, c)
                continue
            for grand in sorted(os.listdir(c)):
                g = os.path.join(c, grand)
                if os.path.isdir(g) and os.path.exists(os.path.join(g, "config.json")):
                    add_model(grand, g)
    if hf_cache and os.path.isdir(hf_cache):
        for entry in sorted(os.listdir(hf_cache)):
            if not entry.startswith("models--"):
                continue
            snaps = os.path.join(hf_cache, entry, "snapshots")
            if not os.path.isdir(snaps):
                continue
            for sha in sorted(os.listdir(snaps)):
                s = os.path.join(snaps, sha)
                if os.path.exists(os.path.join(s, "config.json")):
                    add_model(entry.split("--")[-1], s)
                    break


def status_entry(mid, m):
    o = opts()
    out = {"id": mid, "loaded": m["loaded"], "is_loading": m["loading"], "pinned": m["pinned"],
           "max_context_window": m["ctx"], "model_type": m["type"]}
    if not o.get("no_path"):
        if o.get("wrong_source_path"):
            out["source_path"] = "/private/var/elsewhere/" + mid
        else:
            out["source_path"] = m["path"]
        out["model_path"] = m["path"]
    return out


def vector(text, dims):
    h = hashlib.sha256(text.encode("utf-8")).digest()
    # k/128: exactly representable as float32, so float and base64 agree.
    return [(h[i % len(h)] - 128) / 128.0 for i in range(dims)]


def main():
    argv = sys.argv[1:]
    if argv[:1] == ["--version"]:
        print("omlx 0.7.3 (fake)")
        return 0
    if argv[:1] != ["serve"] or len(argv) != 1:
        print("fake omlx: expected exactly `serve`, got %r" % argv, file=sys.stderr)
        return 2
    os.makedirs(BASE, exist_ok=True)

    # oMLX writes its cluster script under Path.home() at every start.
    home = os.environ.get("HOME", "")
    os.makedirs(os.path.join(home, ".omlx", "bin"), exist_ok=True)
    with open(os.path.join(home, ".omlx", "bin", "x"), "w") as f:
        f.write("#!/bin/sh\n")

    dirs = [d for d in os.environ.get("OMLX_MODEL_DIR", "").split(",") if d]
    hf_enabled = os.environ.get("OMLX_HF_CACHE_ENABLED", "true").lower() != "false"
    hf_cache = None
    if hf_enabled:
        hf_cache = os.environ.get("HF_HUB_CACHE") or os.path.join(home, ".cache", "huggingface", "hub")
    discover(dirs, hf_cache)

    # preload_pinned_models(): anything pinned on disk loads by itself.
    saved = read_settings().get("models", {})
    pinned_at_start = sorted(mid for mid, s in saved.items() if s.get("is_pinned") and mid in MODELS)
    for mid in pinned_at_start:
        MODELS[mid]["pinned"] = True
        MODELS[mid]["loaded"] = True
    for mid, s in saved.items():
        if mid in MODELS and s.get("max_context_window") is not None:
            MODELS[mid]["ctx"] = s["max_context_window"]

    start_opts = opts()
    settings_path = os.path.join(BASE, "settings.json")
    settings = {}
    settings_readable = True
    if os.path.exists(settings_path):
        try:
            with open(settings_path) as f:
                settings = json.load(f)
        except (OSError, ValueError):
            settings_readable = False
    memory = settings.get("memory") or {}
    start_auth = dict(settings.get("auth") or {})
    # Real oMLX, on a fresh home, generates a secret and saves its whole
    # settings file before it answers, the environment's key included
    # (server.py:2528-2533); so does its alias detection (516-533).
    if settings_readable and not start_auth.get("secret_key"):
        saved_start = dict(settings)
        saved_start["auth"] = dict(start_auth, secret_key="fake-secret", api_key=KEY)
        with open(settings_path, "w") as f:
            json.dump(saved_start, f, sort_keys=True)
        settings = saved_start
        event("first-start-save")
    with LOCK:
        with open(os.path.join(BASE, "starts.jsonl"), "a") as f:
            f.write(json.dumps({
                "pid": os.getpid(), "port": PORT, "host": HOST, "argv": argv,
                "model_dirs": dirs, "hf_cache_enabled": os.environ.get("OMLX_HF_CACHE_ENABLED"),
                "hf_cache": hf_cache, "hf_hub_cache_env": os.environ.get("HF_HUB_CACHE"),
                "ssd_cache_max_size": os.environ.get("OMLX_SSD_CACHE_MAX_SIZE"),
                "base_path": BASE, "home": home, "key_set": bool(KEY),
                "models": sorted(MODELS), "pinned_at_start": pinned_at_start,
                "settings_readable": settings_readable,
                "memory_guard_tier": memory.get("memory_guard_tier"),
                "ceiling_gb": memory.get("memory_guard_custom_ceiling_gb"),
                "settings_api_key": start_auth.get("api_key"),
                "keepalive_mode": (settings.get("server") or {}).get("sse_keepalive_mode"),
                "distributed": (settings.get("server") or {}).get("distributed_inference_enabled"),
            }, sort_keys=True) + "\n")

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            # The request line only: never a body.
            sys.stdout.write("INFO: %s\n" % (fmt % args))
            sys.stdout.flush()

        def reply(self, status, obj, save=False):
            body = json.dumps(obj).encode()
            # Recorded before it's sent, so a test that has the reply always
            # finds the record.
            if save:
                save_sent(body)
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            self.wfile.flush()
            return body

        def authorised(self):
            if KEY is None:
                return True
            return self.headers.get("Authorization") == "Bearer " + KEY

        def body(self):
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            try:
                return json.loads(raw or b"{}")
            except ValueError:
                return None

        # GET

        def do_GET(self):
            if self.path == "/health":
                if start_opts.get("never_healthy"):
                    self.reply(503, {"status": "starting"})
                else:
                    self.reply(200, {"status": "healthy"})
                return
            if not self.authorised():
                self.reply(401, {"detail": "Invalid API key"})
                return
            if self.path == "/v1/models/status":
                with LOCK:
                    models = [status_entry(mid, m) for mid, m in sorted(MODELS.items())]
                self.reply(200, {"models": models})
                return
            if self.path == "/admin/api/global-settings":
                effective = list(dirs)
                extra = opts().get("extra_dir")
                if extra:
                    effective.append(extra)
                self.reply(200, {"effective_model_dirs": effective,
                                 "memory": {"memory_guard_tier": memory.get("memory_guard_tier"),
                                            "memory_guard_custom_ceiling_gb": memory.get("memory_guard_custom_ceiling_gb")}})
                return
            if self.path == "/v1/models":
                with LOCK:
                    data = [{"id": mid, "object": "model"} for mid in sorted(MODELS)]
                self.reply(200, {"object": "list", "data": data})
                return
            self.reply(404, {"detail": "Not Found"})

        # PUT

        def do_PUT(self):
            body = self.body()
            if not self.authorised():
                self.reply(401, {"detail": "Invalid API key"})
                return
            m = re.match(r"^/admin/api/models/([^/]+)/settings$", self.path)
            if not m or body is None:
                self.reply(404, {"detail": "Not Found"})
                return
            mid = m.group(1)
            o = opts()
            with LOCK:
                model = MODELS.get(mid)
                if model is None:
                    self.reply(404, {"detail": "Model '%s' not found" % mid})
                    return
                if "is_pinned" in body:
                    if o.get("fail_pin"):
                        event("pin-failed %s" % mid)
                        self.reply(500, {"detail": "could not pin"})
                        return
                    if o.get("ignore_pin"):
                        event("pin-ignored %s" % mid)
                    else:
                        model["pinned"] = bool(body["is_pinned"])
                        event("pin %s %d" % (mid, 1 if model["pinned"] else 0))
                if "max_context_window" in body:
                    if o.get("ignore_ctx"):
                        event("ctx-ignored %s" % mid)
                    else:
                        model["ctx"] = int(body["max_context_window"])
                        event("ctx %s %d" % (mid, model["ctx"]))
                write_settings()
            self.reply(200, {"success": True})

        # POST

        def do_POST(self):
            body = self.body()
            if not self.authorised():
                self.reply(401, {"detail": "Invalid API key"})
                return
            if body is None:
                self.reply(400, {"detail": "bad json"})
                return
            if self.path == "/admin/api/global-settings":
                # Real oMLX applies the ceiling, then saves its whole settings
                # file here, the API key included (R2).
                event("global-settings-post")
                with LOCK:
                    GLOBAL.update(body)
                    if "memory_guard_custom_ceiling_gb" in body:
                        mem = settings.setdefault("memory", {})
                        mem["memory_guard_tier"] = body.get("memory_guard_tier", mem.get("memory_guard_tier"))
                        mem["memory_guard_custom_ceiling_gb"] = body["memory_guard_custom_ceiling_gb"]
                        event("ceiling %s %r" % (mem["memory_guard_tier"], mem["memory_guard_custom_ceiling_gb"]))
                    saved = dict(settings)
                    saved.setdefault("auth", {})["api_key"] = KEY
                    with open(settings_path, "w") as f:
                        json.dump(saved, f, sort_keys=True)
                self.reply(200, {"success": True})
                return
            m = re.match(r"^/v1/models/([^/]+)/(load|unload)$", self.path)
            if m:
                self.load_unload(m.group(1), m.group(2))
                return
            if self.path == "/v1/embeddings":
                self.embeddings(body)
                return
            if self.path == "/v1/chat/completions":
                self.chat(body)
                return
            self.reply(404, {"detail": "Not Found"})

        def load_unload(self, mid, action):
            o = opts()
            with LOCK:
                model = MODELS.get(mid)
                if model is None:
                    self.reply(404, {"detail": "Model '%s' not found" % mid})
                    return
                if model["loading"]:
                    event("%s-409 %s" % (action, mid))
                    self.reply(409, {"detail": "Model '%s' is loading" % mid})
                    return
                if action == "load":
                    if model["loaded"]:
                        self.reply(200, {"status": "loaded"})
                        return
                    model["loading"] = True
                    event("load-start %s" % mid)
                else:
                    if not model["loaded"]:
                        self.reply(200, {"status": "not loaded"})
                        return
                    event("unload %s" % mid)
                    # oMLX aborts running requests at once; its 202 means
                    # they're already being aborted (admin/routes.py).
                    for r in ACTIVE.get(mid, []):
                        if not r["aborted"]:
                            r["aborted"] = True
                            event("abort %s" % mid)
            if action == "load":
                time.sleep(float(o.get("load_delay", 0.2)))
                with LOCK:
                    model["loading"] = False
                    if o.get("fail_load"):
                        event("load-failed %s" % mid)
                        failed = True
                    else:
                        model["loaded"] = True
                        event("loaded %s" % mid)
                        failed = False
                if failed:
                    self.reply(500, {"detail": "Failed to load model"})
                else:
                    self.reply(200, {"status": "loaded"})
                return
            delay = float(o.get("unload_delay", 0.2))

            def later():
                time.sleep(delay)
                with LOCK:
                    # Logged first, so it's there once the status shows it.
                    event("unloaded %s" % mid)
                    model["loaded"] = False
            threading.Thread(target=later, daemon=True).start()
            self.reply(202, {"status": "unloading"})

        def target(self, body):
            mid = body.get("model")
            with LOCK:
                model = MODELS.get(mid)
                if model is None:
                    return None, None
                if not model["loaded"]:
                    event("autoload %s" % mid)
                    model["loaded"] = True
                record = {"aborted": False}
                ACTIVE[mid].append(record)
            return model, record

        def finish(self, mid, record):
            with LOCK:
                if record in ACTIVE.get(mid, []):
                    ACTIVE[mid].remove(record)

        def embeddings(self, body):
            o = opts()
            model, record = self.target(body)
            mid = body.get("model")
            if model is None:
                self.reply(404, {"detail": "Model '%s' not found" % mid})
                return
            try:
                inputs = body.get("input")
                if isinstance(inputs, str):
                    inputs = [inputs]
                enc = body.get("encoding_format") or "float"
                event("request %s embeddings n=%d enc=%s" % (mid, len(inputs or []), enc))
                end = time.time() + float(o.get("embed_delay", 0))
                while time.time() < end:
                    if record["aborted"]:
                        self.reply(500, {"detail": "request aborted"})
                        return
                    time.sleep(0.02)
                alloc = int(float(o.get("alloc_mb", 0)) * 1024 * 1024)
                if alloc:
                    buf = bytearray(alloc)
                    for i in range(0, alloc, 4096):
                        buf[i] = 1
                    del buf
                if o.get("error_envelope"):
                    # oMLX's keepalive commits 200, then an error object.
                    event("done %s" % mid)
                    self.reply(200, {"error": {"message": "Out of memory", "type": "server_error"}}, save=True)
                    return
                dims = int(o.get("dims", 8))
                data = []
                for i, text in enumerate(inputs or []):
                    vec = vector(text if isinstance(text, str) else json.dumps(text), dims)
                    if enc == "base64":
                        emb = base64.b64encode(struct.pack("<%df" % dims, *vec)).decode()
                    else:
                        emb = vec
                    data.append({"object": "embedding", "index": i, "embedding": emb})
                # Logged before the reply, so it precedes anything a client
                # does once it has the answer.
                event("done %s" % mid)
                self.reply(200, {"object": "list", "data": data, "model": mid,
                                 "usage": {"prompt_tokens": len(data), "total_tokens": len(data)}}, save=True)
            finally:
                self.finish(mid, record)

        def chunk(self, data):
            self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            self.wfile.flush()

        def chat(self, body):
            o = opts()
            mid = body.get("model")
            model, record = self.target(body)
            if model is None:
                self.reply(404, {"detail": "Model '%s' not found" % mid})
                return
            try:
                stream = bool(body.get("stream"))
                event("request %s chat stream=%d" % (mid, 1 if stream else 0))
                words = 0
                for msg in body.get("messages") or []:
                    if isinstance(msg, dict) and isinstance(msg.get("content"), str):
                        words += len(msg["content"].split())
                if model["ctx"] is not None and words > model["ctx"]:
                    event("too-long %s" % mid)
                    self.reply(400, {"detail": "Prompt too long: %d tokens exceeds max_context_window %d"
                                               % (words, model["ctx"])})
                    return
                pieces = int(o.get("pieces", 4))
                if not stream and o.get("stall"):
                    # Real oMLX's non-streaming keep-alive: a space now and
                    # then while the answer is computed (server.py:3208).
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    try:
                        for _ in range(36000):
                            self.chunk(b" ")
                            self.wfile.flush()
                            time.sleep(0.3)
                    except (BrokenPipeError, ConnectionResetError, OSError):
                        self.close_connection = True
                        event("client-gone %s" % mid)
                    return
                if not stream:
                    event("done %s" % mid)
                    self.reply(200, completion(mid, pieces), save=True)
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                self.wfile.flush()
                delay = float(o.get("chunk_delay", 0.05))
                events = sse_events(mid, pieces)
                sent = b""
                try:
                    time.sleep(float(o.get("first_delay", 0)))
                    for i, data in enumerate(events):
                        if o.get("stall") and i == 2:
                            # Keep-alives as SSE comments, as real oMLX sends
                            # in the "comment" mode mlx-bar sets.
                            for _ in range(36000):
                                self.chunk(b": keep-alive\n\n")
                                self.wfile.flush()
                                time.sleep(0.3)
                        if record["aborted"]:
                            err = b'data: {"error": {"message": "aborted"}}\n\n'
                            self.chunk(err)
                            self.wfile.write(b"0\r\n\r\n")
                            self.wfile.flush()
                            return
                        self.chunk(data)
                        sent += data
                        if i + 1 < len(events):
                            time.sleep(delay)
                    save_sent(sent)
                    event("done %s" % mid)
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, OSError):
                    self.close_connection = True
                    event("client-gone %s" % mid)
            finally:
                self.finish(mid, record)

    try:
        server = ThreadingHTTPServer((HOST, PORT), Handler)
    except OSError as e:
        print("ERROR: [Errno %d] address already in use (%s:%d)" % (e.errno or 0, HOST, PORT), flush=True)
        return 1
    server.daemon_threads = True
    event("start %d %d pinned=%s" % (os.getpid(), PORT, ",".join(pinned_at_start)))
    event("ceiling %s %r" % (memory.get("memory_guard_tier"), memory.get("memory_guard_custom_ceiling_gb")))
    for mid in pinned_at_start:
        event("preload %s" % mid)
    print("INFO: fake omlx serving %d models on %s:%d" % (len(MODELS), HOST, PORT), flush=True)
    server.serve_forever()
    return 0


def completion(mid, pieces):
    return {
        "id": "chatcmpl-fake-omlx", "object": "chat.completion", "created": 1700000000, "model": mid,
        "choices": [{"index": 0, "message": {"role": "assistant", "content": "".join(content(pieces))},
                     "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 7, "completion_tokens": pieces, "total_tokens": 7 + pieces},
    }


def content(pieces):
    words = ["Hello", " from", " fake", " oMLX", "."]
    return [words[i % len(words)] for i in range(pieces)]


def sse_events(mid, pieces):
    def ev(obj):
        return b"data: " + json.dumps(obj).encode() + b"\n\n"

    def delta(d, finish=None):
        return {"id": "chatcmpl-fake-omlx", "object": "chat.completion.chunk", "created": 1700000000, "model": mid,
                "choices": [{"index": 0, "delta": d, "finish_reason": finish}]}

    out = [ev(delta({"role": "assistant", "content": ""}))]
    out += [ev(delta({"content": c})) for c in content(pieces)]
    out.append(ev(delta({}, "stop")))
    out.append(b"data: [DONE]\n\n")
    return out


if __name__ == "__main__":
    sys.exit(main())
