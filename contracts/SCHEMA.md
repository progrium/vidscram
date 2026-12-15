# Contracts · schema v1

Frozen for parallel implementation (plan §2). The Zig types in this directory are the source of truth; this page documents their JSON forms. Changes go through the integration lane (E) and bump a version.

| Contract | Zig type | File | JSON form |
|---|---|---|---|
| Collection | `Manifest`, `Source`, `FrameRef`, `Fragment` | `collection.zig` | `manifest.json` document, `fragments.jsonl` lines |
| Query | `Query` | `query.zig` | `query` lines |
| Candidate | `Candidate`, `Costs` | `candidate.zig` | `candidate` lines |
| Render event | `RenderEvent`, `Transition`, `Fallback` | `render_event.zig` | `render_event` lines |
| Run report | `RunReport` | `run_report.zig` | `report.json` document |

Shared pieces: `types.zig` (clock, IDs, vectors, costs), `jsonl.zig` (reader/writer), `ring.zig` (SPSC ring), `rng.zig` (pinned PRNG), `causality.zig` (test harness), `engine.zig` (engine entry point, loaded collection, run settings).

## Engine entry point

Replay, live mode and the causality harness all drive `engine/audio`'s `pub const Engine` the same way: `init(gpa, *const engine.Context)`, then `processBlock(block_start, input, output, rec)` once per 64-frame block, then `deinit`. `Context` holds the `Loaded` collection (manifest, PCM, fragments, frames) and `Settings` (preset, continuity, gains, active groups). Everything the engine passes to `rec.emit` lands in `trace.jsonl` in emission order. `causality.run` is the single block-feeding loop.

## Clock and units

* Every position is an **integer count of 48 kHz sample frames** (`Sample = i64`). Fields named `*_pts` use the source's time base. Measured wall time appears only in `RunReport.percentiles` entries with `"clock": "wall"` (nanoseconds). Simulated and wall time are never mixed in one field.
* **Engine clock.** Input sample *i* and output sample *i* share one duplex counter that starts at 0 when the engine is armed. Block *k* covers `[64k, 64k + 64)` on both sides.
* **Schedule.** An attack with onset *o* is due at `o + 384` (`schedule_offset`). Its query may observe `[0, o + 168)` (`attack_prefix`). That leaves `384 - 168 = 216` samples for block rounding, detection, search, handoff and the output block. After the worst-case block rounding (63) and one output block (64), about 89 samples remain. The render event records every step exactly, so slack can be measured per event.
* **Source positions.** `source_sample` is an offset from the source's first PCM sample. Its position in `audio.pcm` is `pcm_start + source_sample`. Nothing crosses `pcm_end`.

## Index vectors

Both index spaces use **L1 distance**. Lane B owns both layouts and defines them in `engine/dsp`. Changing a layout bumps `collection.feature_version`.

| Kind | Floats | Layout |
|---|---|---|
| attack | 12 | 8 compressed band values, 3 rise values, 1 brightness. Scaled so that L1 is the attack score (spec §5). |
| body | 32 | Cue-weighted perceptual layout built from `dsp.body.Features` (`dsp.bodyQueryVector` live, `dsp.describeSource` at import): 20 ERB values (the lowest eight bands summed in pairs), centroid, RMS and high-band fraction of all four hops, periodicity, flatness and pitch. Each group is scaled by its cue's share of the body score, so L1 approximates the perceptual distance. There are no collection standardization stats. |

Spec §4 originally specified the body index as 24 log-mel energies plus 6 deltas, periodicity and log2 pitch, searched with L2. M2 (`reports/search/M2.md`) measured that layout's recall of the exhaustive perceptual winner at only ~67% in the top 32, even at 256 candidates. The final cue-weighted L1 vector (feature_version 2) reaches 98.0% (percussion), 96.8% (speech) and 95.8% (melody) on the ten-minute generated corpus. Following spec §6, the fix went into the features, not the search budget. Real-recording recall is still unverified.

## JSON lines

One flat object per line. The first key is `"type"`, followed by the record's fields in declaration order. Padding fields (`_pad*`) are never written. Readers ignore unknown keys, so new fields may be appended. Removing or renaming a field is a contract change.

Encodings that differ from plain JSON:

| Zig type | JSON | Why |
|---|---|---|
| `FragmentId`, `GroupMask` | 16-digit lowercase hex string | stay exact in jq and JavaScript |
| `Vector` | array of exactly `len` numbers (12 attack, 32 body) | |
| `Cost` | number in [0, 1], or `null` when the cue is omitted | NaN is not JSON |
| enums | tag name string | |
| `f32` | shortest decimal that round-trips the f64 widening | parse back as `f32` |

### `fragment` (Collection index entry)

```json
{"type":"fragment","fragment_id":"7abc01c049838e14","source_id":0,"kind":"attack","source_sample":4800,"features_ref":-1,"vector":[0.45, … 12 values]}
```

`fragment_id = first 8 bytes (LE) of SHA-256("hackz.fragment.v1" ‖ source_hash ‖ source_sample i64 LE ‖ feature_version u32 LE ‖ kind u8)` — `FragmentId.derive`. Attack fragments point at the backtracked rising edge. Body fragments point at the **end** of their observation window and play forward from it.

### `perception.bin`

Per-position perceptual features for exact reranking (spec §4). The file is a packed array of `engine/dsp/body.zig` `Features` records: `extern struct`, 152 bytes each, little-endian, no header. `Fragment.features_ref` is the **record index** into this array (byte offset = `features_ref × 152`), or −1 when a fragment has none. `dsp.describeSource` numbers records per source; the importer offsets them by the running record count when concatenating sources. A body fragment points at its own record. An attack fragment points at the first of three consecutive onset-aligned records (5, 10 and 15 ms after the edge). The layout belongs to perception (lane B) and is versioned by `feature_version`. A size or field change bumps it, and collections built under another feature version are rejected.

### `query`

```json
{"type":"query","event_id":1,"observation_end":7368,"onset_sample":7200,"deadline":7584,"active_groups":"ffffffffffffffff","kind":"attack","vector":[…12]}
```

Invariant: `onset_sample ≤ observation_end ≤ deadline`, and `observation_end` ≤ the samples delivered when the query was issued. The query may depend only on input `[0, observation_end)`. `zig build test` checks this with `causality.expectCausal`.

### `candidate`

```json
{"type":"candidate","event_id":1,"fragment_id":"fedcba9876543210","source_id":1,"kind":"body","source_sample":9600,"retrieval_distance":0.125,"perceptual_distance":0.25,"costs":{"band":null,"rise":null,"brightness":null,"timbre":0.1,"dynamics":0.2,"texture":0.3,"pitch":null,"level":null}}
```

`retrieval_distance` is L1 in both spaces. Ranking is a total order: lower distance first, then lower `fragment_id` (`candidate.rank`). Use `retrievalLessThan` for index order and `perceptualLessThan` after reranking. Omitted perceptual distances sort last.

### `render_event`

```json
{"type":"render_event","event_id":1,"observation_end":7368,"ready_sample":7368,"due_sample":7584,"actual_sample":7584,"source_id":0,"transition":"attack","fallback":"none","source_cursor":4800,"gain":0.5}
```

| Field | Meaning |
|---|---|
| `observation_end` | copied from the query |
| `ready_sample` | when the decision reached the renderer; `due_sample - ready_sample` is slack (negative means late) |
| `due_sample` | scheduled output sample |
| `actual_sample` | output sample where the event took effect; `-1` when `transition` is `dropped` |
| `source_cursor` | source sample audible at `actual_sample` |
| `gain` | linear gain at `actual_sample` |

`transition` ∈ `attack`, `continue`, `crossfade`, `fade_out`, `dropped`. `fallback` ∈ `none`, `attack_deadline`, `body_deadline`, `no_candidate`, `stale_event`, `source_boundary`, `panic`. **Video follows `actual_sample`**, never `due_sample`.

### `manifest.json`

```json
{
  "version": 1, "feature_version": 1, "sample_rate": 48000,
  "sources": [{
    "source_id": 0, "group": 0, "path": "src0.mkv", "hash": "sha256:…",
    "pcm_start": 0, "pcm_end": 48000,
    "time_base": {"num": 1, "den": 1000},
    "audio_pts_origin": 40, "video_pts_origin": 0,
    "frames": [{"pts": 0, "byte_offset": 0, "byte_len": 43200}, …],
    "proxy_codec": "rgb24", "proxy_width": 160, "proxy_height": 90
  }]
}
```

`proxy_codec` is `rgb24` (raw frames) or `jpeg` (baseline JPEG per frame). `proxy_width`/`proxy_height` of 0 mean unknown; readers may infer. These three fields were appended after v1 froze; readers default them, so the version is unchanged.

`Manifest.validate` rejects other `version`, `feature_version` or `sample_rate` values, and overlapping or empty bounds. PTS are on the original timeline. `Source.ptsOfSample` and `Source.frameAt` map a source sample to its PTS and to the proxy frame on screen.

### `report.json`

```json
{
  "version": 1, "commit": "…", "machine": {"os": "linux", "arch": "x86_64", "cpu": "", "zig_version": "0.17.1"},
  "mode": "replay", "seed": 1548372766,
  "inputs": [{"path": "performance.wav", "hash": "sha256:…"}],
  "percentiles": [{"name": "attack_slack", "clock": "simulated", "count": 4, "p50": 89, "p95": 89, "p99": 89, "max": 89}],
  "misses": {"late_attacks": 0, "late_bodies": 0, "fallbacks": 0, "underruns": 0, "frame_misses": 0},
  "evidence": ["out.wav", "trace.jsonl"],
  "checks": [{"name": "device_timing", "status": "unverified", "detail": "no Mac runner"}]
}
```

`status` ∈ `pass`, `fail`, `unverified`. A check defaults to `unverified`. A missing device, corpus or listener result never becomes `pass`. `RunReport.overall()` is `fail` if any check fails, else `unverified` if any check is unverified or none ran.

## Ring records

`Fragment`, `Query`, `Candidate` and `RenderEvent` are `extern struct`s with explicit padding and frozen sizes (168, 184, 72 and 64 bytes). A comptime check rejects implicit padding, so records compare and hash bytewise. Pass them through `Ring(T, capacity)`: preallocated, single producer, single consumer, and `push` returns false instead of blocking.

## Causality harness

`causality.expectCausal(Engine, gpa, input, cut, seed)` runs an engine twice: once on intact input, and once with every sample from `cut` replaced by seeded noise. Every record emitted while only samples before `cut` were delivered must be identical, and so must every output sample before `cut`. Every record's `observation_end` must be ≤ the samples delivered at emission. The engine shape is documented at the top of `causality.zig`. The harness's own test runs a toy engine at every block boundary and proves that an engine reading one block ahead is caught.
