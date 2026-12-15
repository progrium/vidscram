//! Perception evaluation (lane B): the log-mel baseline, labeled corpora,
//! the B1 prefix and body comparison, and the listening-trial generator.
//!
//!   corpus    generated sounds, or real recordings from labels.jsonl
//!   baseline  log-mel scorer the perceptual scorer is compared against
//!   b1        first-hit and body accuracy for both scorers
//!   trials    blinded A/B clips, answer key and selection traces
//!   preference  listener judgments → preference with a resampled interval
//!   run       the whole spike: results.json, report.json, summary
//!
//! `main.zig` is the command-line runner. See B1.md for the measurements
//! and the decision.

const std = @import("std");
pub const contracts = @import("contracts");
pub const dsp = @import("dsp");

pub const wav = @import("wav.zig");
pub const synth = @import("synth.zig");
pub const corpus = @import("corpus.zig");
pub const baseline = @import("baseline.zig");
pub const b1 = @import("b1.zig");
pub const trials = @import("trials.zig");
pub const preference = @import("preference.zig");
pub const m2 = @import("m2.zig");
pub const run = @import("run.zig");

test {
    std.testing.refAllDecls(@This());
}
