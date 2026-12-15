# Physical measurements

## Analog latency (spec §9.1)

**Rig.** A pulse generator (or a DAC channel of a second interface) produces isolated electrical hits. Split it with a passive Y: one leg to the instrument's input, the other to channel 1 of an independent recorder. Record the instrument's wet output on channel 2. Mute the dry path (`--audition off`).

**Procedure.**
1. Load the three-attack collection (`zig-out/fixtures/tiny/collection` works) and arm in Percussion.
2. Send 1 000 hits with randomized spacing (150–600 ms) so they land on every buffer phase.
3. Detect both edges against each channel's noise floor (threshold 6 dB over floor, backtrack to the rising edge).
4. Latency = channel 2 edge − channel 1 edge for each matched pair. Unmatched channel-1 hits are misses; unmatched channel-2 events are false triggers.
5. Repeat with the complete collection and video active.

**Pass:** detection ≥ 99%, p95 ≤ 15 ms, p99 ≤ 20 ms. Report p50, misses and false triggers too.

Analysis tool: planned as `hackz analyze-latency <recording.wav>` (two-channel WAV in, report.json out), so capture is the only manual step.

## Display lag (spec §9.4)

**Rig.** A photodiode taped to the reference display, feeding channel 1 of the recorder; instrument wet output on channel 2. Use the fixture's flash clips (any source whose frames change color on each hit).

**Procedure.** 200 isolated triggers. Lag = photodiode edge − audio edge. Check again after 30 minutes for drift.

**Pass:** p95 lag ≤ 33 ms on a 60 Hz display, no drift trend after 30 minutes.
