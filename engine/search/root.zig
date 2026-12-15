//! Search(kind, vector, active groups, k, deadline) into caller-owned storage. Exact scan first.
//!
//! Owner: lane C (retrieval). Skeleton created by the integration bootstrap; the owning
//! lane replaces it. Import shared types from `contracts` only.

const std = @import("std");
pub const contracts = @import("contracts");

test {
    std.testing.refAllDecls(@This());
}
