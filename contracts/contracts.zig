//! Frozen cross-lane contracts for Scrambled Hackz (plan §2).
//! Changes go through the integration lane (E). See contracts/SCHEMA.md.

const std = @import("std");

pub const types = @import("types.zig");
pub const collection = @import("collection.zig");
pub const query = @import("query.zig");
pub const candidate = @import("candidate.zig");
pub const render_event = @import("render_event.zig");
pub const run_report = @import("run_report.zig");
pub const jsonl = @import("jsonl.zig");
pub const ring = @import("ring.zig");
pub const rng = @import("rng.zig");
pub const causality = @import("causality.zig");
pub const engine = @import("engine.zig");

pub const Sample = types.Sample;
pub const SourceId = types.SourceId;
pub const EventId = types.EventId;
pub const FragmentId = types.FragmentId;
pub const Kind = types.Kind;
pub const Vector = types.Vector;
pub const GroupMask = types.GroupMask;
pub const Cost = types.Cost;
pub const sample_rate = types.sample_rate;
pub const block_frames = types.block_frames;
pub const schedule_offset = types.schedule_offset;

pub const Manifest = collection.Manifest;
pub const Source = collection.Source;
pub const Fragment = collection.Fragment;
pub const Query = query.Query;
pub const Candidate = candidate.Candidate;
pub const Costs = candidate.Costs;
pub const RenderEvent = render_event.RenderEvent;
pub const Transition = render_event.Transition;
pub const Fallback = render_event.Fallback;
pub const RunReport = run_report.RunReport;
pub const Ring = ring.Ring;
pub const SplitMix64 = rng.SplitMix64;

// Ring records have frozen sizes and no implicit padding, so records can
// be compared and hashed bytewise. A size change is a contract change.
comptime {
    for (.{ Vector, Fragment, Query, Candidate, RenderEvent }) |T| {
        var sum = 0;
        for (@typeInfo(T).@"struct".field_types) |F| sum += @sizeOf(F);
        if (sum != @sizeOf(T)) @compileError("implicit padding in " ++ @typeName(T));
    }
    std.debug.assert(@sizeOf(Vector) == 132);
    std.debug.assert(@sizeOf(Fragment) == 168);
    std.debug.assert(@sizeOf(Query) == 184);
    std.debug.assert(@sizeOf(Candidate) == 72);
    std.debug.assert(@sizeOf(RenderEvent) == 64);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("roundtrip_test.zig");
}
