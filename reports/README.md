# Reports

Run reports (`contracts/run_report.zig`, schema in `contracts/SCHEMA.md`) for runs whose evidence is worth keeping. Each run directory keeps its output WAV, preview video, `trace.jsonl` and `report.json` together.

Keep generated-fixture results and human-recorded results in separate subdirectories. A check that was not run stays `unverified`.
