//! Engine clock: duplex sample counter, input→output mapping with the fixed schedule offset, device path calibration.
//!
//! Owner: lane A (audio). Skeleton created by the integration bootstrap; the owning
//! lane replaces it. Import shared types from `contracts` only.

const std = @import("std");
pub const contracts = @import("contracts");

test {
    std.testing.refAllDecls(@This());
}
