//! `zig build bench` entry point for retrieval benchmarks.
//!
//! Owner: lane C (retrieval). Skeleton created by the integration
//! bootstrap; the owning lane replaces it.

const std = @import("std");
pub const contracts = @import("contracts");
pub const search = @import("search");
pub const fixture = @import("fixture");

pub fn main() void {
    std.debug.print("bench-search: no benchmarks yet\n", .{});
}
