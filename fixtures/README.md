# Fixtures

`zig build fixtures` writes `zig-out/fixtures/tiny/`. Everything is generated locally from `fixtures/tiny.zig` with the pinned seed `0x5C4A4B1E00000001` and the SplitMix64 in `contracts/rng.zig`. Synthesis uses only `+ - * /` and `floor`, so the bytes are identical on every architecture. `zig build test` regenerates the fixture in memory and checks every file against `golden.zig`. After an intentional change, run `zig build fixtures-golden`, then tell every lane, because a changed fixture is a fixture version change.

Generated media stays out of git. Human-recorded material goes in a separate, opt-in corpus and never in this directory.

Other lanes can skip the files and use the module directly: `@import("fixture").tiny` exposes the layout constants and `generate(gpa)`.

## tiny

| File | Contents |
|---|---|
| `src0.wav`, `src1.wav` | 1 s sources, mono s16 48 kHz. These are the canonical originals, and their hashes are the source hashes. |
| `src0.rgb`, `src1.rgb` | raw rgb24 frames, 160×90 at 30 fps |
| `src0.mkv`, `src1.mkv` | the same audio and video in Matroska (FFV1 + PCM, lossless, all-intra) with stream offsets. Skip with `-Dmkv=false`. |
| `collection/manifest.json` | reference Collection manifest for the WAV sources |
| `collection/audio.pcm` | src0 ++ src1, s16 LE, with the source boundary at sample 48000 |
| `collection/frames.pack` | the rgb frames concatenated. The manifest frame table points into this file. |
| `collection/fragments.jsonl` | **test-only vector table**: 7 attack fragments (12-d) and 146 body fragments (32-d) from class prototypes plus seeded jitter. These are not real descriptors. |
| `performance.wav` | 0.9 s performance: four hits over a −60 dB noise floor |
| `queries.jsonl` | one attack query per performance hit, observing exactly the 168-sample prefix |
| `selections.jsonl` | hand-authored render events in output order |
| `expected.json` | every expected position, offset, hash and nearest neighbour below |

### Sources

| Source | Sounds (source sample) | Audio PTS origin | Video PTS origin | Video frames |
|---|---|---|---|---|
| src0 (group 0) | kick 4800, kick 14400, kick 24000, hat 33600. Silence elsewhere. | 40 ms | 0 | 32 |
| src1 (group 1) | hat 2400, pluck 9600 (300 ms, voiced 440 Hz), kick 28800 | 0 | 100 ms | 27 |

Time base is 1/1000. src0's audio starts 1920 samples after its video. src1's video starts 4800 samples after its audio. Kicks are 100 ms, hats 50 ms and plucks 300 ms. The repeated kicks in src0 are bit-identical. A source's sample 0 is collection sample `pcm_start` (0 or 48000).

**Frames.** Rows 0–9 are a 16-cell barcode, 10 px per cell, MSB first: `(source_id << 12) | frame_index`, with white = 1. The rest of the frame shows the sound audible at the frame's PTS: kick (220,40,40), hat (40,200,60), pluck (40,80,220), silence (32,32,32), and black before the first audio sample. Frame *i* has PTS `video_pts_origin + round(i·1000/30)`.

**Decoding the .mkv.** Pass `-fps_mode passthrough`. Otherwise FFmpeg duplicates frames to fill the 100 ms gap in src1, and frame indices no longer match. With that flag, decoded pixels and samples equal the .rgb and .wav byte for byte (checked with FFmpeg 6.1.1). The pinned options are in `ffmpeg.zig`.

### Performance

| Event | Sound | Onset | Block offset | Due (onset + 384) | Level | Hand-authored choice |
|---|---|---|---|---|---|---|
| 1 | kick | 7200 | 32 | 7584 | 0.5 | src0 @ 4800 |
| 2 | hat | 12037 | 5 | 12421 | 0.8 | src0 @ 33600 |
| 3 | pluck | 19000 | 56 | 19384 | 1.0 | src1 @ 9600 |
| 6 | kick | 34001 | 17 | 34385 | 0.7 | src1 @ 28800 |

Onsets are the first sample of each sound. Before an onset there is only the noise floor (|x| ≤ 33).

`selections.jsonl` also holds:

* Event 4: a body `continue` 20 ms into the pluck.
* Event 5: a body result that arrives 64 samples after its deadline. It is `dropped` with fallback `body_deadline`.
* Event 7: a `crossfade` into src0 at 46800, then a 2 ms `fade_out` with fallback `source_boundary` that ends exactly on src0's last sample.

`expected.json` → `performance_hits[].nearest_attack` is the exact L1 nearest attack fragment for each query, with ties broken by stable ID. It is always the right sound class, so retrieval can be tested before perception lands.
