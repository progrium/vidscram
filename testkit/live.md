# Live checks · reference Mac

**Rig.** Apple Silicon Mac, one full-duplex wired interface at 48 kHz / 64 frames, local SSD, 60 Hz display. Close other audio apps. Plug in power.

**Prerequisite.** The Core Audio adapter (lane A, M6) and `hackz live`. Until then these checks cannot run.

## Callback deadline

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/hackz live ./collection --buffer 64 --duration 1800 --stress rapid-cuts --out runs/live-$(date +%F)
./zig-out/bin/hackz report runs/live-$(date +%F)
```

- Measure every callback's wall time (`clock: "wall"`, ns) and report p50/p95/p99/max under the `rapid-cuts` load (a new attack every 50–150 ms, body cuts every hop, full collection active).
- **Pass:** p99 < 400 000 ns. Report the device's actual buffer size and safety offsets with the result.

## Thirty-minute isolation run

- Same command. Count underruns from the device's overload notifications and late attacks from render events with `ready_sample > due_sample`.
- At minute 10, stall video decoding for 2 s (`--stall-video 600:2`). Audio must continue, and the first recovered frame must match the current `actual_sample` cursor (check `video_cursor` in the trace).
- **Pass:** 0 underruns, late attacks < 1% of attacks, no audio disturbance during the stall.

Run unattended once the Mac is configured; a CI self-hosted runner labelled `mac-reference` can execute both and upload the run directory.
