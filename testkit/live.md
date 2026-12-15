# Live checks · reference Mac

**Rig.** Apple Silicon Mac, one full-duplex wired interface at 48 kHz / 64 frames, local SSD, 60 Hz display. Close other audio apps. Plug in power.

**Prerequisite.** Zig 0.17.1 (`ci/install-zig.sh` works on macOS) or the `hackz-aarch64-macos` binary from CI. FFmpeg only to index your own media.

## What `hackz live` does

`hackz live <collection>` runs the engine on Core Audio: microphone in, wet output on every channel of the output device, 64-frame blocks, the matcher on its own thread, and a window that shows the frame of whatever is audible. One device with input and output (an interface) runs a single duplex I/O proc. A separate microphone and headphones run two I/O procs joined by a short lock-free ring; the ring's fill is reported and adds to the latency.

On exit (Ctrl-C, Escape, closing the window or `--duration`) it writes `report.json`, `summary.txt` and `live.json` into the run directory and prints the summary. Every measurement below is taken automatically:

| Check | How it is measured |
|---|---|
| `device` | Sample rate and buffer size read back from the devices, and the frame counts of the actual I/O cycles |
| `live_latency_estimate_below_15ms` | Device-reported latency + stream latency + safety offset on both sides, one buffer each side, the 384-sample schedule and the mean ring fill. An estimate, not a measurement; `analog_latency_p95_15ms` still needs the loopback rig |
| `live_callback_p99_below_0.4ms` | Wall time of every engine block, histogram in 1 µs bins. Judged only with `--stress rapid-cuts` |
| `live_zero_underruns_30min` | Device overload notifications (`kAudioDeviceProcessorOverload`) and render events with `ready_sample > due_sample`. Fails on any overload; passes only after 1800 s of rapid cuts with `--stall-video 600:2` |
| `device_stream_continuity` | I/O cycles whose sample time skipped, engine blocks that ran short of input, ring overflows |
| `input_signal` | Microphone peak and RMS. Silence almost always means the terminal app has no microphone permission |
| `handoffs_complete`, `worker_on_time` | Every ring hand-off (jobs, decisions, trace, video, recording) and how many attacks fell back to a resident |
| `video_follow`, `video_stall_recovery` | Decode time per frame; after a stall, whether the first new frame is the audio cursor's frame, and whether audio was disturbed during it |

`in.wav` and `out.wav` (16-bit, what the engine heard and played) and `trace.jsonl` are kept for diagnosis; `--no-record` skips the WAVs.

## Quick run

```sh
git pull && zig build -Doptimize=ReleaseFast
./zig-out/bin/hackz live --list-devices
./zig-out/bin/hackz live ./collection --input "MacBook Pro Microphone" --output "External Headphones" --duration 60
```

Send back `summary.txt` and `live.json` from the run directory.

`--mode scramble|units|ideal` works live as in replay. Ideal adds 10 ms (it waits for each 10 ms frame) and needs a collection indexed with descriptors. On the built-in speakers a feedback guard is on by default: mic blocks quieter than the output peak minus 12 dB are treated as the speakers' echo and ignored (`--feedback-guard <dB>` to tune, `off` to disable).

## Callback deadline

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/hackz live ./collection --buffer 64 --duration 1800 --stress rapid-cuts --stall-video 600:2 --out runs/live-$(date +%F)
./zig-out/bin/hackz report runs/live-$(date +%F)
```

- Measure every callback's wall time (`clock: "wall"`, ns) and report p50/p95/p99/max under the `rapid-cuts` load (a new attack every 50–150 ms, body cuts every hop, full collection active).
- **Pass:** p99 < 400 000 ns. Report the device's actual buffer size and safety offsets with the result.

## Thirty-minute isolation run

- Same command. Count underruns from the device's overload notifications and late attacks from render events with `ready_sample > due_sample`.
- At minute 10, stall video decoding for 2 s (`--stall-video 600:2`). Audio must continue, and the first recovered frame must match the current `actual_sample` cursor (`video_stall_recovery`; every refresh is in `video.jsonl`).
- **Pass:** 0 underruns, late attacks < 1% of attacks, no audio disturbance during the stall.

Run unattended once the Mac is configured; a CI self-hosted runner labelled `mac-reference` can execute both and upload the run directory.
