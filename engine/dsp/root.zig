//! Causal descriptors shared by import and performance, and the exact
//! perceptual scorer (spec §4 and §5). Owner: lane B (perception).
//!
//! Everything here is stateless or fixed-size and takes no allocator, so
//! the matcher and the importer can call the same code:
//!
//!   attackVector / attackFeatures   3.5 ms attack prefix → 12-float vector
//!                                   (plain L1 is the attack score)
//!   body.analyze                    history ending now → body.Features
//!   bodyVector                      body.Features → 32-float index vector
//!                                   (plain L1 approximates the body score)
//!   bodyQueryVector                 live history → index vector, or null
//!   describeSource                  import: one source's PCM → attack and
//!                                   body fragments with their features
//!   score.attackScore / bodyScore   exact perceptual distances and costs
//!   score.weights                   cue weights of an engine preset
//!   score.levelPenalty              residual level term
//!   History                         rolling input with contiguous tails
//!
//! Samples are f32 in [-1, 1] (i16 / 32768) at 48 kHz mono.

const std = @import("std");
pub const contracts = @import("contracts");

pub const fft = @import("fft.zig");
pub const bands = @import("bands.zig");
pub const attack = @import("attack.zig");
pub const body = @import("body.zig");
pub const score = @import("score.zig");
pub const describe = @import("describe.zig");
pub const History = @import("history.zig").History;

pub const AttackFeatures = attack.Features;
pub const BodyFeatures = body.Features;
pub const BodyStats = body.Stats;
pub const Preset = score.Preset;
pub const Weights = score.Weights;
pub const Scored = score.Scored;

pub const attackFeatures = attack.attackFeatures;
pub const attackVector = attack.attackVector;
pub const bodyVector = body.indexVector;
pub const bodyQueryVector = describe.bodyQueryVector;
pub const describeSource = describe.describeSource;
pub const describeSourceI16 = describe.describeSourceI16;
pub const Description = describe.Description;
pub const attackScore = score.attackScore;
pub const bodyScore = score.bodyScore;
pub const levelPenalty = score.levelPenalty;
pub const presetWeights = score.weights;

/// Convert one s16 sample to the float range every descriptor expects.
pub inline fn fromI16(x: i16) f32 {
    return @as(f32, @floatFromInt(x)) * (1.0 / 32768.0);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("fixture_test.zig");
}
