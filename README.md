# Scrambled Hackz

A low-latency audiovisual sampling instrument. Beatbox or speak into a microphone and hear, and see, matching fragments of a video collection. Everything lives in one Zig application, `hackz`.

Status: bootstrap. The cross-lane contracts and the seeded fixture are frozen; the engine lanes build on them.

## Build

Requires Zig **0.17.1** (pinned in `ci/ZIG_VERSION`; `ci/install-zig.sh` installs it) and FFmpeg for the `.mkv` fixtures.

```sh
zig build                      # zig-out/bin/hackz
zig build test                 # contracts, causality harness, fixture goldens, all lanes
zig build fixtures             # zig-out/fixtures/tiny (add -Dmkv=false without FFmpeg)
zig build bench -Doptimize=ReleaseFast
```

## Layout

| Path | Owner | What |
|---|---|---|
| `contracts/` | E · Integration | Frozen types: Collection, Query, Candidate, Render event, Run report. See `contracts/SCHEMA.md`. |
| `fixtures/` | E | Seeded fixture generator and golden hashes. See `fixtures/README.md`. |
| `cmd/hackz/` | E | CLI entry point |
| `ci/`, `.github/` | E | Pinned toolchain and Linux CI |
| `reports/` | E | Kept run reports |
| `engine/audio/`, `engine/clock/` | A · Audio | Fake duplex device, trigger, scheduler, renderer |
| `engine/dsp/`, `eval/perception/` | B · Perception | Causal descriptors and perceptual scorer |
| `engine/search/`, `bench/search/` | C · Retrieval | Vector search and benchmarks |
| `tools/import/`, `media/video/` | D · Media | Importer and trace-driven video |

Each lane edits only its own paths. Each lane directory is a module whose root is `root.zig` (`main.zig` for bench). `build.zig` wires the imports. Lanes import shared types only from `contracts` and test data from `fixture`. Contract changes go through E.
