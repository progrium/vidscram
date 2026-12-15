# Test kit for checks that need hardware or people

`hackz check` and `hackz replay` report these as `unverified` until someone runs them. Each page lists the setup, the command, the measurement and the pass rule from the spec. Record results with `hackz report` conventions: a `report.json` per run under `reports/<rig or panel>/<date>/`, with generated-fixture and human-recorded results kept apart.

| Check (report name) | Page | Needs | Pass rule |
|---|---|---|---|
| `live_callback_p99_below_0.4ms` | [live.md](live.md) | Reference Mac + interface | callback p99 < 0.4 ms |
| `live_zero_underruns_30min` | [live.md](live.md) | Reference Mac + interface | 0 underruns, < 1% late attacks over 30 min of rapid cuts; 2 s video stall leaves audio untouched |
| `analog_latency_p95_15ms` | [physical.md](physical.md) | Signal generator, splitter, independent recorder | ≥ 99% detection, wet p95 ≤ 15 ms, p99 ≤ 20 ms |
| `display_lag_p95_33ms` | [physical.md](physical.md) | Photodiode on the reference display | p95 lag ≤ 33 ms over 200 flashes |
| `listener_preference_60pct` | [listening.md](listening.md) | 12 listeners × 60 trials | ≥ 60% preference, 95% CI above chance |
