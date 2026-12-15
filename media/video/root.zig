//! Proxy frame pack and trace-driven video player that follows RenderEvent.actual_sample.
//!
//! Owner: lane D (media). Skeleton created by the integration bootstrap; the owning
//! lane replaces it. Import shared types from `contracts` only.

const std = @import("std");
pub const contracts = @import("contracts");

test {
    std.testing.refAllDecls(@This());
}
