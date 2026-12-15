//! Causal descriptors shared by import and performance (attack 12-float, body 32-float vectors, perceptual features).
//!
//! Owner: lane B (perception). Skeleton created by the integration bootstrap; the owning
//! lane replaces it. Import shared types from `contracts` only.

const std = @import("std");
pub const contracts = @import("contracts");

test {
    std.testing.refAllDecls(@This());
}
