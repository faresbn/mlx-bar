#!/usr/bin/python3
# SPDX-License-Identifier: Apache-2.0
#
# A stand-in for `hf download`, for mlx-bar's downloader tests (plan §11,
# R29). Standard library only; installed by DownloadTestSupport.swift as
# engines/optiq/<folder>/bin/hf.
#
# It does what mlx-bar relies on `hf download --local-dir` for, and nothing
# else:
#   - `download <repo> --revision <rev> --local-dir <dir>`
#   - each file is written as
#     <dir>/.cache/huggingface/download/<n>.<etag>.<random>.incomplete, in
#     chunks, then renamed into place, with a `.metadata` note beside it
#   - a file already in place at its full size, with its note, is skipped,
#     so running it again resumes file by file
#   - as huggingface_hub 1.33 does (file_download.py:2003), each attempt
#     writes a new partial file from the start: a partial file an earlier
#     run left behind is never reused
#
# Where the repo's files come from, and how it misbehaves, is in
# `fake-hf.json` beside it: {"hub": {"<repo>": "<folder>"}, "control": "<folder>"}.
# Files in the control folder, read at each step:
#   env        write the environment and argv here (JSON), then carry on
#   pid        write this process's pid here
#   slow       seconds to sleep after each chunk (e.g. "0.05")
#   chunk      chunk size in bytes (default 65536)
#   fail       print this as an error and exit 1 before writing anything
#   corrupt    the name of one file to write with its last byte flipped
#   started    created once the first chunk is written

import json
import os
import sys
import time
import uuid

here = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(here, "fake-hf.json")) as f:
    cfg = json.load(f)
control = cfg["control"]


def flag(name):
    p = os.path.join(control, name)
    if not os.path.exists(p):
        return None
    with open(p) as f:
        return f.read().strip()


def main(argv):
    if len(argv) < 2 or argv[1] != "download":
        print("Error: fake hf only downloads", file=sys.stderr)
        return 2
    repo = argv[2]
    args = argv[3:]
    opts = {}
    i = 0
    while i < len(args):
        if args[i].startswith("--") and i + 1 < len(args):
            opts[args[i]] = args[i + 1]
            i += 2
        else:
            i += 1

    env_path = flag("env")
    if env_path is not None:
        with open(os.path.join(control, "env.json"), "w") as f:
            json.dump({"env": dict(os.environ), "argv": argv}, f)
    with open(os.path.join(control, "pid"), "w") as f:
        f.write(str(os.getpid()))

    failure = flag("fail")
    if failure is not None:
        print("\x1b[1m\x1b[31mError: " + failure + "\x1b[0m", file=sys.stderr)
        print("Hint: set HF_DEBUG=1 as environment variable for full traceback.", file=sys.stderr)
        return 1

    source = cfg["hub"].get(repo)
    if source is None:
        print("Error: Repository Not Found for url: " + repo, file=sys.stderr)
        return 1
    local = opts["--local-dir"]
    notes = os.path.join(local, ".cache", "huggingface", "download")
    os.makedirs(notes, exist_ok=True)
    with open(os.path.join(local, ".cache", "huggingface", ".gitignore"), "w") as f:
        f.write("*\n")

    slow = float(flag("slow") or "0")
    chunk = int(flag("chunk") or "65536")
    corrupt = flag("corrupt")

    names = []
    for root, dirs, files in os.walk(source):
        for n in files:
            names.append(os.path.relpath(os.path.join(root, n), source))
    names.sort()

    for k, rel in enumerate(names):
        src = os.path.join(source, rel)
        dst = os.path.join(local, rel)
        note = os.path.join(notes, rel + ".metadata")
        size = os.path.getsize(src)
        if os.path.exists(dst) and os.path.getsize(dst) == size and os.path.exists(note):
            continue
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        os.makedirs(os.path.dirname(note), exist_ok=True)
        tmp = os.path.join(notes, "f%d.etag.%s.incomplete" % (k, uuid.uuid4().hex[:8]))
        with open(src, "rb") as s, open(tmp, "wb") as t:
            while True:
                data = s.read(chunk)
                if not data:
                    break
                t.write(data)
                t.flush()
                if not os.path.exists(os.path.join(control, "started")):
                    open(os.path.join(control, "started"), "w").close()
                if slow:
                    time.sleep(slow)
        if corrupt == rel:
            with open(tmp, "r+b") as t:
                t.seek(-1, 2)
                b = t.read(1)
                t.seek(-1, 2)
                t.write(bytes([b[0] ^ 0xFF]))
        os.replace(tmp, dst)
        with open(note, "w") as f:
            f.write(opts.get("--revision", "") + "\n")
        print("downloaded " + rel)
    print("✓ Downloaded")
    print("  path: " + local)
    return 0


sys.exit(main(sys.argv))
