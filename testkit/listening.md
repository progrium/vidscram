# Listening test (spec §9, primary quality criterion)

**Design.** For each held-out target, play the target, then two level-matched alternatives (perceptual ranker vs nearest log-mel, identical candidate pools, timing and rendering) in random order. Question: "Which sounds more like the target?" Hide video and source names. Disable cut penalties for isolated trials.

- Attack trials: first 50 ms of the fragment chosen from only 3.5 ms of evidence.
- Sequence trials: 500 ms with continuity on.
- Include cross-source imitations, same-pitch different-timbre pairs, voiced vs breathy vowels, bright attacks with different decays.
- ≥ 12 listeners × 60 randomized trials, balanced across presets and durations. Split tuning and evaluation by source recording and performer.

**Materials.** Agents generate the trial set (planned: `hackz trials --corpus <eval corpus> --out trials/`, writing WAV triplets plus a blinded key) from the opt-in evaluation corpus whose held-out portion was reserved before tuning.

**Analysis.** Ties count as half a vote. Report the preference with a 95% confidence interval from resampling both listeners and targets, broken down by preset and duration.

**Pass:** ≥ 60% preference for the perceptual ranker with the interval above 50%. If not, keep the simpler baseline as an option. A scorer's own distance is never evidence of listener preference.
