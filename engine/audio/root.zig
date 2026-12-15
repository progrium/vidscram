//! Audio engine: fake duplex device, attack trigger, sample-accurate scheduler, renderer. 64-frame blocks, no allocator in the render path.
//!
//! Owner: lane A (audio). Skeleton created by the integration bootstrap; the owning
//! lane replaces it. Import shared types from `contracts` only.

const std = @import("std");
pub const contracts = @import("contracts");

test {
    std.testing.refAllDecls(@This());
}
