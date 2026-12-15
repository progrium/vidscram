//! Importer: FFmpeg-driven decode to 48 kHz mono PCM with preserved PTS, attack/body indexing, collection writer.
//!
//! Owner: lane D (media). Skeleton created by the integration bootstrap; the owning
//! lane replaces it. Import shared types from `contracts` only.

const std = @import("std");
pub const contracts = @import("contracts");

test {
    std.testing.refAllDecls(@This());
}
