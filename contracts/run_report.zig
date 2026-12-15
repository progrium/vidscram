//! Run report contract: one report.json per run, written outside the
//! callback by `hackz report` or any lane's harness.
//!
//! Rule: a check that was not run, or whose device, corpus or listeners
//! were missing, is `unverified`. Nothing missing ever becomes `pass`.

const std = @import("std");
const t = @import("types.zig");

pub const version: u32 = 1;

pub const Mode = enum { fixtures, replay, live, bench, eval };

pub const Status = enum { pass, fail, unverified };

/// Which clock a measurement came from. Never mix them in one entry.
pub const Clock = enum {
    /// Engine sample clock, deterministic under replay. Unit: samples.
    simulated,
    /// Measured wall time. Unit: nanoseconds.
    wall,
};

pub const Machine = struct {
    os: []const u8,
    arch: []const u8,
    cpu: []const u8 = "",
    zig_version: []const u8,
};

pub const InputHash = struct {
    path: []const u8,
    /// "sha256:<64 hex>"
    hash: []const u8,
};

pub const Percentiles = struct {
    name: []const u8,
    clock: Clock,
    count: u64,
    p50: f64,
    p95: f64,
    p99: f64,
    max: f64,
};

pub const Misses = struct {
    late_attacks: u64 = 0,
    late_bodies: u64 = 0,
    fallbacks: u64 = 0,
    underruns: u64 = 0,
    frame_misses: u64 = 0,
};

pub const Check = struct {
    name: []const u8,
    status: Status = .unverified,
    detail: []const u8 = "",
};

pub const RunReport = struct {
    version: u32 = version,
    commit: []const u8,
    machine: Machine,
    mode: Mode,
    seed: u64,
    inputs: []const InputHash = &.{},
    percentiles: []const Percentiles = &.{},
    misses: Misses = .{},
    /// Paths relative to the run directory: output WAV, preview MP4,
    /// trace JSONL, comparison clips.
    evidence: []const []const u8 = &.{},
    checks: []const Check = &.{},

    /// Overall result: fail if any check failed, unverified if any check
    /// is unverified or none ran, pass otherwise.
    pub fn overall(self: RunReport) Status {
        if (self.checks.len == 0) return .unverified;
        var s: Status = .pass;
        for (self.checks) |c| switch (c.status) {
            .fail => return .fail,
            .unverified => s = .unverified,
            .pass => {},
        };
        return s;
    }
};

test "missing checks never pass" {
    const r: RunReport = .{ .commit = "x", .machine = .{ .os = "linux", .arch = "x86_64", .zig_version = "0.17.1" }, .mode = .replay, .seed = 1 };
    try std.testing.expectEqual(Status.unverified, r.overall());
    var checks = [_]Check{ .{ .name = "a", .status = .pass }, .{ .name = "b" } };
    var r2 = r;
    r2.checks = &checks;
    try std.testing.expectEqual(Status.unverified, r2.overall());
    checks[1].status = .fail;
    try std.testing.expectEqual(Status.fail, r2.overall());
}
