#!/usr/bin/python3
# SPDX-License-Identifier: Apache-2.0
#
# A stand-in for `optiq serve`, for mlx-bar's serving tests (plan §11, R29).
# Standard library only; installed by FakeOptiq.swift as
# engines/optiq/<folder>/bin/optiq.
#
# It does what mlx-bar relies on optiq for, and nothing else:
#   - `serve --model DIR --host H --port P ...`; a taken port prints optiq's
#     "address already in use" and exits 1
#   - `Authorization: Bearer $OPTIQ_API_KEY` on every path but /health; a
#     wrong or missing key gets 401, an unknown path 404 (after auth, as
#     optiq's auth layer does)
#   - GET /health: 503 while "loading", then 200
#   - POST /v1/chat/completions: SSE when "stream" is true, JSON otherwise,
#     with reasoning_content and usage; HTTP/1.1, chunked for streams
#
# Behaviour comes from the model folder's name, the part before the first
# "-": normal, slowfirst, stall, errmid, neverhealthy, exit3. Numbers come
# from `fake.json` in the model folder:
#   load_delay   seconds before /health turns 200 (default 0.2)
#   first_delay  seconds before the first event (slowfirst; default 3)
#   chunk_delay  seconds between events (default 0.05)
#   pieces       content pieces in the answer (default 4)
#   stall_after  events sent before going silent (stall; default 2)
#   error_after  events sent before an abrupt close or exit 3 (default 1)
#
# Events go to $OPTIQ_HOME/events.log, one line each, never a request's
# text: "start NAME PID PORT", "request NAME stream=0|1", "done NAME",
# "client-gone NAME". The exact bytes of each answer go to
# $OPTIQ_HOME/sent/<n>.bin, so a test can compare the relay byte for byte.

import json
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOME = os.environ.get("OPTIQ_HOME", ".")
KEY = os.environ.get("OPTIQ_API_KEY")
LOCK = threading.Lock()
COUNTER = [0]


def event(text):
    with LOCK:
        with open(os.path.join(HOME, "events.log"), "a") as f:
            f.write(text + "\n")


def save_sent(data):
    with LOCK:
        COUNTER[0] += 1
        n = COUNTER[0]
    d = os.path.join(HOME, "sent")
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "%d-%d.bin" % (os.getpid(), n)), "wb") as f:
        f.write(data)


def parse(args):
    opts = {}
    i = 0
    while i < len(args):
        a = args[i]
        if a.startswith("--") and i + 1 < len(args) and not args[i + 1].startswith("--"):
            opts[a] = args[i + 1]
            i += 2
        else:
            opts[a] = True
            i += 1
    return opts


def main():
    argv = sys.argv[1:]
    if argv[:1] == ["--version"]:
        print("mlx-optiq, version 0.8.2 (fake)")
        return 0
    if argv[:1] != ["serve"]:
        print("fake optiq: unexpected %r" % argv[:1], file=sys.stderr)
        return 2
    opts = parse(argv[1:])
    model_dir = opts.get("--model", "")
    host = opts.get("--host", "127.0.0.1")
    port = int(opts.get("--port", "0"))
    name = os.path.basename(model_dir.rstrip("/"))
    behaviour = name.split("-")[0]
    params = {}
    try:
        with open(os.path.join(model_dir, "fake.json")) as f:
            params = json.load(f)
    except (OSError, ValueError):
        pass
    started = time.time()
    ready_at = started + float(params.get("load_delay", 0.2))

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            # The request line only, as uvicorn's access log: never a body.
            sys.stdout.write("INFO: %s\n" % (fmt % args))
            sys.stdout.flush()

        def reply(self, status, obj):
            body = json.dumps(obj).encode()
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

        def do_GET(self):
            if self.path == "/health":
                if behaviour == "neverhealthy" or time.time() < ready_at:
                    self.reply(503, {"status": "loading"})
                else:
                    self.reply(200, {"status": "ok"})
                return
            if not self.authorised():
                self.reply(401, {"error": "unauthorized"})
                return
            self.reply(404, {"detail": "Not Found"})

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            if not self.authorised():
                self.reply(401, {"error": "unauthorized"})
                return
            if self.path != "/v1/chat/completions":
                self.reply(404, {"detail": "Not Found"})
                return
            try:
                body = json.loads(raw or b"{}")
            except ValueError:
                self.reply(400, {"error": {"message": "bad json"}})
                return
            stream = bool(body.get("stream"))
            event("request %s stream=%d" % (name, 1 if stream else 0))
            if stream:
                self.stream()
            else:
                time.sleep(float(params.get("first_delay", 3)) if behaviour == "slowfirst" else 0)
                sent = self.reply(200, completion(name, int(params.get("pieces", 4))))
                save_sent(sent)
                event("done %s" % name)

        def chunk(self, data):
            self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            self.wfile.flush()

        def stream(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.wfile.flush()
            delay = float(params.get("chunk_delay", 0.05))
            events = sse_events(name, int(params.get("pieces", 4)))
            sent = b""
            try:
                if behaviour == "slowfirst":
                    time.sleep(float(params.get("first_delay", 3)))
                for i, data in enumerate(events):
                    if behaviour == "stall" and i == int(params.get("stall_after", 2)):
                        time.sleep(3600)
                    if behaviour in ("errmid", "exit3") and i == int(params.get("error_after", 1)):
                        if behaviour == "exit3":
                            os._exit(3)
                        # An abrupt close: the chunked body never ends.
                        self.connection.shutdown(socket.SHUT_RDWR)
                        self.close_connection = True
                        event("aborted %s" % name)
                        return
                    self.chunk(data)
                    sent += data
                    if i + 1 < len(events):
                        time.sleep(delay)
                # Recorded before the final chunk: once mlx-bar sees the end it
                # may stop this engine (a swap), and a record written after
                # that would be lost.
                save_sent(sent)
                event("done %s" % name)
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                self.close_connection = True
                event("client-gone %s" % name)

    try:
        server = ThreadingHTTPServer((host, port), Handler)
    except OSError as e:
        print("ERROR: [Errno %d] error while attempting to bind on address ('%s', %d): address already in use"
              % (e.errno or 0, host, port), flush=True)
        return 1
    server.daemon_threads = True
    event("start %s %d %d" % (name, os.getpid(), port))
    print("INFO: fake optiq serving %s on %s:%d" % (name, host, port), flush=True)
    server.serve_forever()
    return 0


def completion(name, pieces):
    return {
        "id": "chatcmpl-fake",
        "object": "chat.completion",
        "created": 1700000000,
        "model": name,
        "choices": [{
            "index": 0,
            "message": {"role": "assistant", "content": "".join(content(pieces)), "reasoning_content": "Thinking."},
            "finish_reason": "stop",
        }],
        "usage": {"prompt_tokens": 7, "completion_tokens": pieces, "total_tokens": 7 + pieces},
    }


def content(pieces):
    words = ["Hello", " from", " the", " fake", " engine", "."]
    return [words[i % len(words)] for i in range(pieces)]


def sse_events(name, pieces):
    def ev(obj):
        return b"data: " + json.dumps(obj).encode() + b"\n\n"

    def delta(d, finish=None):
        return {"id": "chatcmpl-fake", "object": "chat.completion.chunk", "created": 1700000000, "model": name,
                "choices": [{"index": 0, "delta": d, "finish_reason": finish}]}

    out = [ev(delta({"role": "assistant", "content": ""})), ev(delta({"reasoning_content": "Thinking."}))]
    out += [ev(delta({"content": c})) for c in content(pieces)]
    out.append(ev(delta({}, "stop")))
    out.append(ev({"id": "chatcmpl-fake", "object": "chat.completion.chunk", "created": 1700000000, "model": name,
                   "choices": [], "usage": {"prompt_tokens": 7, "completion_tokens": pieces,
                                             "total_tokens": 7 + pieces}}))
    out.append(b"data: [DONE]\n\n")
    return out


if __name__ == "__main__":
    sys.exit(main())
