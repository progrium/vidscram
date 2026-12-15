//! Offline reference renderer. Rebuilds the wet output from render events
//! alone, one attack at a time, so tests can require that the trace
//! explains every output sample bit for bit: nothing plays that has no
//! event, and every attack sits exactly at its `actual_sample`.

const std = @import("std");
const contracts = @import("contracts");
const Sample = contracts.Sample;
const core = @import("core.zig");
const Bank = @import("bank.zig").Bank;

pub const Error = error{ UnknownResident, OutOfOrder };

/// Render every `attack` event into `out` (which starts at sample 0).
/// A `fade_out` with fallback `panic` releases the voice it names.
pub fn render(bank: *const Bank, r: core.Render, events: []const contracts.RenderEvent, out: []f32) Error!void {
    @memset(out, 0);
    var prev_start: Sample = -1;
    for (events, 0..) |e, ei| {
        if (e.transition != .attack) continue;
        if (e.actual_sample <= prev_start) return error.OutOfOrder;
        prev_start = e.actual_sample;
        const index = residentOf(bank, e) orelse return error.UnknownResident;
        const res = bank.residents[index];

        // The voice is released by the next attack or by a panic fade.
        var release_at: ?Sample = null;
        for (events[ei + 1 ..]) |n| {
            if (n.transition == .attack or (n.transition == .fade_out and n.fallback == .panic and n.event_id == e.event_id)) {
                release_at = n.actual_sample;
                break;
            }
        }
        var pos: Sample = 0;
        while (pos < res.len) : (pos += 1) {
            const at = e.actual_sample + pos;
            if (at >= out.len) break;
            var env = r.shape(pos, res.len);
            if (release_at) |ra| if (at >= ra) {
                if (at - ra >= r.release_len) break;
                env *= r.release(at - ra);
            };
            out[@intCast(at)] += core.Render.voiceSample(bank.sample(index, pos), e.gain, env);
        }
    }
    for (out) |*s| s.* = r.finish(s.*);
}

fn residentOf(bank: *const Bank, e: contracts.RenderEvent) ?u8 {
    for (bank.slice(), 0..) |res, i| {
        if (res.source_id == e.source_id and res.source_sample == e.source_cursor) return @intCast(i);
    }
    return null;
}
