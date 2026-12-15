# Scrambled Hackz

A low-latency audiovisual sampling instrument. Beatbox or speak into a microphone and hear, and see, matching fragments of a video collection. Everything lives in one Zig application, `hackz`.

Status: **replay-tested headless instrument (M5)**. `hackz index` builds a collection, and `hackz replay` plays a WAV performance through the real engine with video. A ten-minute generated replay passes every runnable check: [reports/m5-generated/M5.md](reports/m5-generated/M5.md). Live mode (`hackz live`, Core Audio, M6) is built and cross-compiled for Apple Silicon but has not run on a Mac yet; it reports its own timing, underruns and latency estimate on exit ([testkit/live.md](testkit/live.md)). Physical measurements and listener tests are not done yet and are marked unverified. See [testkit/](testkit/README.md).

## Build

Requires Zig **0.17.1** (pinned in `ci/ZIG_VERSION`; `ci/install-zig.sh` installs it) and FFmpeg for the `.mkv` fixtures.

```sh
zig build                      # zig-out/bin/hackz
zig build test                 # contracts, causality harness, fixture goldens, all lanes
zig build fixtures             # zig-out/fixtures/tiny (add -Dmkv=false without FFmpeg)
zig build bench -Doptimize=ReleaseFast
ci/check.sh                    # E1: every lane's suite + hackz check → zig-out/check/report.json
zig build fixtures-long        # ten-minute corpus (~115 MB) for the M5 replay
./zig-out/bin/hackz replay zig-out/fixtures/long/collection zig-out/fixtures/long/performance.wav \
    --out runs/long --truth zig-out/fixtures/long/truth.jsonl
./zig-out/bin/hackz live --list-devices            # macOS: audio devices
./zig-out/bin/hackz live <collection> --duration 60 # macOS: mic in, headphones out, video window
ci/live-fake.sh                # live mode's threads and report on a fake device (any OS)
```

`--mode` picks how sound is chosen (replay and live):

| Mode | What plays |
|---|---|
| `beats` (default) | The original Scrambled Hackz scheme. The source is beat-tracked and cut into sixteenth notes. Your input is cut into slices of the same length, each starting at an onset. Every slice is answered one slice later by the whole sixteenth that sounds most like it, with its video. Silence gives silence. The same sound keeps getting the same piece. |
| `scramble` | Every 5 ms, the closest position anywhere in the collection to the last 50 ms of input; cuts when something closer turns up (`--continuity` prices cuts). |
| `units` | The collection cut at its onsets. A hit picks a unit and may switch only at 5, 10, 25, 50 and 100 ms; then the unit plays on. |
| `ideal` | The closest 10 ms of source for every 10 ms of input, at 10 ms more latency. |

`beats` compares sounds with a psychoacoustic descriptor of the whole slice: specific loudness in 24 Bark bands over five time segments (outer-ear weighting, masking spread between bands, Zwicker's compressive exponent, level removed), sharpness, tonalness, pitch strength and the temporal centroid of loudness. The performer's long-term spectrum is matched to the source's, so a microphone and a mastered mix are compared by how each sound differs from its own side's average. `hackz beats-eval <collection>` measures whether excerpts of the source come back as themselves and whether repeated sounds get the same piece; `hackz beats-eval <collection> --wav take.wav` shows what one performance got. See `engine/audio/beats.zig`.

`hackz check` and `hackz replay` write a `report.json` whose checks are `pass`, `fail` or `unverified`. Hardware and listener checks stay unverified until run with the [test kit](testkit/README.md).

## Layout

| Path | Owner | What |
|---|---|---|
| `contracts/` | E · Integration | Frozen types: Collection, Query, Candidate, Render event, Run report. See `contracts/SCHEMA.md`. |
| `fixtures/` | E | Seeded fixture generator and golden hashes. See `fixtures/README.md`. |
| `cmd/hackz/` | E | CLI entry point |
| `ci/`, `.github/` | E | Pinned toolchain and Linux CI |
| `reports/` | E | Kept run reports and golden replay hashes (`reports/golden`, refresh with `hackz check --bless`) |
| `testkit/` | E | Procedures for live, physical and listener checks |
| `engine/audio/`, `engine/clock/` | A · Audio | Fake duplex device, trigger, scheduler, renderer, live runtime and Core Audio adapter |
| `engine/dsp/`, `eval/perception/` | B · Perception | Causal descriptors and perceptual scorer |
| `engine/search/`, `bench/search/` | C · Retrieval | Vector search and benchmarks |
| `tools/import/`, `media/video/` | D · Media | Importer, trace-driven video, live frame follower and macOS window |

Each lane edits only its own paths. Each lane directory is a module whose root is `root.zig` (`main.zig` for bench). `build.zig` wires the imports. Lanes import shared types only from `contracts` and test data from `fixture`. Contract changes go through E.
