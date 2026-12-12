# mlx-bar

One Mac app for the local models you run. mlx-bar installs and supervises its own inference engines, keeps every model inside the memory your Mac can actually spare, and gives every other app a single local address to talk to.

It covers three runtimes:

- **[OptiQ](https://pypi.org/project/mlx-optiq/)** (`optiq serve`), for OptiQ mixed-precision models
- **MLX through [oMLX](https://github.com/jundot/omlx)**, for plain MLX models and embeddings, with several models resident at once
- **Apple's on-device Foundation Model**, through [apfel](https://github.com/Arthur-Ficial/apfel), with nothing to download

Other apps (AnythingLLM, the `openai` SDK, anything that speaks the OpenAI API) connect only to mlx-bar at `http://127.0.0.1:8000/v1`. mlx-bar decides which engine runs each model.

## Status

This is the first usable version (milestones M0 to M5), built and run on a 16 GB Apple Silicon MacBook Pro on macOS 27. It loads, answers with and unloads every model it recommends on that machine. It is a personal tool first, published as it is.

Not built yet: tool calls and `/v1/messages`, reranking, a full native window, an Apple model playground, Hugging Face search, and a side-by-side lab. Until then the interface is a menu-bar menu, a first-launch window and a Settings window.

## What it does

- **Installs its own engines.** On first launch it installs optiq and oMLX into its own folder, from pinned versions and hashes (`Resources/engines/*.lock.txt`), with visible progress. No Homebrew, and one copy of each engine on the Mac. If it finds other copies, it offers to move them to the Trash and moves nothing without your confirmation.
- **Picks a first model by your Mac's memory.** Under 24 GB it recommends Qwen3.5-4B-OptiQ; 24 to 32 GB, Gemma 4 12B (QAT, OptiQ); 32 GB and up, Qwen3.8-27B-OptiQ. Or start straight away with Apple's on-device model.
- **Finds the models you already have** in LM Studio's folder, oMLX's folder and the Hugging Face cache, lists each once, and flags broken or empty copies. It reads those folders and writes nothing there unless you ask it to copy or remove something.
- **Runs each model on the engine that suits it.** OptiQ models go to optiq; other MLX models and embeddings go to oMLX.
- **Guards memory.** Nothing loads unless it fits mlx-bar's budget and what the Mac can spare, counting the model, its context and the temporary memory of processing a prompt. When a load doesn't fit, it asks, with "Don't ask again" available. The context ceiling is 64K.
- **Serves one endpoint.** `/v1/models`, `/v1/chat/completions` and `/v1/embeddings`, on 127.0.0.1 and ::1 only.
- **Leaves nothing behind.** Quitting stops every engine; a crash leaves nothing running.

## Requirements

- Apple Silicon Mac on macOS 27 or later
- Swift 6 toolchain (Xcode or the command line tools) to build
- Disk space for engines (about 2 GB) and models

## Build

```bash
Scripts/fetch-engine-assets.sh   # downloads the pinned engine files, checked against Resources/engines/assets.sha256
Scripts/build.sh                 # release build → build.nosync/mlx-bar.app
Scripts/build.sh --run           # build, then relaunch
```

The app is ad-hoc signed: it runs on the Mac that built it, but isn't signed for distribution. There's no Xcode project; it's a SwiftPM package (`Package.swift`) plus a script that assembles the bundle. Build output goes to `*.nosync` folders so iCloud never syncs it.

Move the built app to Applications before turning on its login item. An app run from an iCloud-synced folder can stall at login, and mlx-bar says so.

## Connect a client

| Field | Value |
|---|---|
| Base URL | `http://127.0.0.1:8000/v1` |
| Model | any model id from `/v1/models` |

mlx-bar was built against AnythingLLM's built-in oMLX connection, including embeddings for its documents. A check from a fresh AnythingLLM install is still to be run.

## Tests

```bash
Scripts/test.sh                   # everything, about 6 minutes
Scripts/test.sh --filter NAME     # one test class
```

Use `Scripts/test.sh` rather than plain `swift test`: it builds and signs the test bundle, keeps all data inside `.build.nosync`, and runs process tests one class at a time under time limits. Engines are faked in `Tests/fixtures/`. Live tests against a real optiq run only when `MLXBAR_LIVE_MODEL` points at a model folder (see `Tests/MLXBarTests/LiveEnvironment.swift`).

## Where things live

| Path | What |
|---|---|
| `Sources/MLXBarCore/` | Engines, supervision, model registry, downloads, the memory gate and the HTTP front door (Swift 6 language mode) |
| `Sources/MLXBar/` | The app: menu bar, first launch, Settings |
| `Tests/` | Unit, contract and opt-in live tests |
| `~/Library/Application Support/mlx-bar/` | The running app's data, engines and downloaded models |

Code comments cite sections of the private design notes this was built from (for example "plan §11" or "R31"). Those notes aren't included; the comments around each reference say what it decided.

## Credits and licence

mlx-bar is Apache-2.0 (see [LICENSE](LICENSE)). It contains code derived from oMLX's macOS app (Apache-2.0) and adapted from apfel (MIT), and builds on Hummingbird (Apache-2.0). The app carries oMLX's engine files unmodified, including mlx-embeddings, which is GPLv3 and kept as a separate package. [NOTICE](NOTICE) lists every derived file, library and engine with its licence.

The oMLX and OptiQ names and marks are their projects' own; mlx-bar uses neither.
