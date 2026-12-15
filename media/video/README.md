# Media lane (D): import, proxies and the video player

| Piece | File | What it does |
|---|---|---|
| Importer | `tools/import/root.zig` | FFmpeg → `audio.pcm` (mono s16le 48 kHz), `frames.pack` (JPEG proxies), `manifest.json` with PTS tables and stream offsets, plus `fragments.jsonl` / `perception.bin` from the shared extractor. `hackz index <media> --out <collection>`. |
| JPEG decoder | `jpeg.zig` | Baseline JPEG → rgb24 with fixed scratch, no allocation per frame. |
| Pack access | `pack.zig` | Proxy codec and size, byte ranges, frame-table checks. |
| Timeline | `timeline.zig` | Render events → what is audible at each output sample. |
| Player | `player.zig` | Per-refresh frame choice plus a simulated decoder with a bounded cache. |
| Preview (M4) | `preview.zig` | `renderPreview`: player → identity check → MP4 with the run's audio. |
| Barcodes | `barcode.zig` | Frame identity in generated footage. |
| D1 spike | `d1/main.zig` | `zig build d1 -Doptimize=ReleaseFast`; results in `d1/RESULTS.md`. |

## Import

Each media file in the directory (sorted by name, `.wav` and common video containers) becomes one source. A file with no video stream gets an empty frame table. FFmpeg runs three times per file:

1. `ffprobe` reads each stream's time base and start PTS.
2. The first audio stream is decoded to mono 48 kHz s16le and appended to `audio.pcm`. Its first sample is `source_sample` 0, and `audio_pts_origin` is the audio stream's start PTS rescaled to the video time base.
3. The first video stream is decoded with `-copyts -fps_mode passthrough -enc_time_base:v demux`. Every decoded frame keeps its original PTS. No frame is duplicated or dropped to fill a gap. The frames are scaled to fit the proxy size, letterboxed, and encoded as baseline JPEG (`mjpeg`, `-q:v 5`, yuvj420p). A `tee` output writes the JPEG stream to `frames.pack` and a `framecrc` listing of the same packets. The listing gives each frame's PTS and byte length, so the table needs no JPEG parsing. The importer checks that every range starts with SOI and ends with EOI, and that PTS strictly increase.

**Descriptors (M3).** Each source's PCM goes through `dsp.describeSourceI16`. That is lane B's shared causal extractor, the same code the engine runs live. Attack and body fragments are appended to `fragments.jsonl`. Their `dsp.body.Features` records are packed into `perception.bin`, and each `features_ref` is offset by the running record count. Reimporting identical media gives byte-identical `fragments.jsonl` and `perception.bin` (unit test, and checked on the ten-minute long fixture). `--no-describe` skips this step. The ten-minute long fixture indexes in 12 s (ReleaseFast, 4 cores): 1,210 attack and 75,198 body fragments, 12 MB of `perception.bin` and 62 MB of `fragments.jsonl`.

Known limits: an audio stream with timestamp gaps is concatenated without filling the gaps. The importer does not escape `:`, `|` or `[` in the output path that it passes to FFmpeg's `tee`.

## Picture follows sound (spec §8)

The audio clock is the master. Refresh *r* happens at output sample `phase + r·48000/hz`. At each refresh the player follows these rules:

1. If an **attack** started since the previous refresh, the player shows the latest such attack at its current cursor. A new attack gets priority for one refresh, even if something else is audible by now.
2. Otherwise it shows the **dominant audible fragment** at T. During the first half of a 2 ms crossfade, that is the outgoing side.
3. During **silence** it holds the previous target. After 250 ms of silence it shows black.
4. The frame shown is the proxy whose presentation interval contains the cursor's original PTS (`Source.frameAt`). Before a source's first frame it shows black.

Segments come from `RenderEvent.actual_sample`, never `due_sample`. Dropped events never play. A `fade_out` plays for 2 ms, then silence follows.

The decoder serves requests in this priority order:

- *now*: the frame the display needs at this refresh.
- *next*: the frame predicted for the next refresh, using only decisions already ready at this refresh.
- *speculative*: the first frame of each attack or crossfade, as soon as its `ready_sample` passes.

A newer *now* or *next* request replaces the older one, so missed frames are never queued for catch-up. When the target is not decoded yet, the display holds its last frame and counts a miss. Decoded frames live in an LRU cache, and the frame on screen is pinned. Stall windows block the decoder. After a stall the decoder resumes at the latest request, which is the current cursor.

The simulation runs on output-sample time with a fixed decode cost, so counts are deterministic. Physical display lag is not modeled.

## `renderPreview` (used by `hackz replay`)

```zig
var st = try video.renderPreview(gpa, io, &loaded, events, out_dir, .{
    .mp4 = "preview.mp4",        // null: no FFmpeg
    .audio = "out.wav",          // muxed if present in out_dir
    .refresh_log = "video.jsonl",
    .barcode = .fixture,         // null: skip identity check
});
defer st.deinit(gpa);
// st.identity_mismatches == 0, st.frames_held, st.obsolete_dropped, st.refreshes, st.cuts
```

The identity check reads the barcode of every shown frame and compares it with the frame that the player chose. Each refresh is logged as a `video_refresh` JSON line `(output_sample, source_id, frame_index, held)`, with `-1` for black.

## Memory

- `frames.pack` stays on disk or memory-mapped. Only the frame table (24 bytes per frame) is resident.
- The decoded cache holds `cache_frames` × w × h × 3 bytes. At 640×360 that is 0.69 MB per frame, so the default of 16 frames is 11 MB and 32 frames is 22 MB.
- The decoder's scratch planes take 3 × w × h bytes.

See `d1/RESULTS.md` for the measured pack size per ten minutes.
