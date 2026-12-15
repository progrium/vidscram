//! Audio engine: fake duplex device, attack trigger, sample-accurate
//! scheduler, renderer. 64-frame blocks, no allocator in the render path.
//!
//! Owner: lane A (audio). Import shared types from `contracts` only.
//!
//! `Engine` is the entry point replay, live mode and the causality harness
//! drive (contracts/engine.zig). It is the callback `Core` plus a
//! simulated worker handoff, so a replay is deterministic: the matcher
//! runs when the callback issues a job and its decision is released a
//! whole number of callbacks later. `live.zig` runs the same `Core` and
//! matcher with a real worker thread.

const std = @import("std");
pub const contracts = @import("contracts");
pub const clock = @import("clock");
const dsp = @import("dsp");
const search = @import("search");
const Sample = contracts.Sample;
const block = contracts.block_frames;

pub const bands = @import("bands.zig");
pub const bank = @import("bank.zig");
pub const beats = @import("beats.zig");
pub const beats_eval = @import("beats_eval.zig");
pub const core = @import("core.zig");
pub const coreaudio = @import("coreaudio.zig");
pub const ideal = @import("ideal.zig");
pub const descriptor = @import("descriptor.zig");
pub const live = @import("live.zig");
pub const matcher = @import("matcher.zig");
pub const reference = @import("reference.zig");
pub const select = @import("select.zig");
pub const spike_a1 = @import("spike_a1.zig");
pub const trigger = @import("trigger.zig");

pub const Bank = bank.Bank;
pub const Core = core.Core;
pub const Recorder = contracts.causality.Recorder;

/// How long the simulated worker takes, in callbacks between the query
/// and the callback that drains its decision. 1 is a worker that answers
/// within one callback period.
pub const Handoff = union(enum) {
    fixed: u32,
    /// Per event: `table[(event_id - 1) % table.len]`. 0 means the result
    /// never arrives.
    table: []const u32,

    fn of(h: Handoff, id: contracts.EventId) u32 {
        return switch (h) {
            .fixed => |n| n,
            .table => |tb| tb[@intCast((id - 1) % tb.len)],
        };
    }
};

pub const Options = struct {
    handoff: Handoff = .{ .fixed = 1 },
    /// Test hook: the worker answers with this resident, whatever the
    /// descriptor says. Lets a test tell a late result from the fallback.
    forced_resident: ?u8 = null,
    /// Answers body jobs. Without one, no body jobs are issued and a
    /// selection holds until the gate closes or its source ends.
    body: ?select.Selector = null,
    /// Simulated worker latency for body decisions.
    body_handoff: Handoff = .{ .fixed = 1 },
    core: core.Config = .{},

    /// The settings replay and live mode run with: the voice follows the
    /// input gate and envelope.
    pub fn performance(settings: contracts.engine.Settings) Options {
        var opts: Options = .{};
        opts.core.hold = .gate;
        opts.core.trigger.gate_threshold = settings.gate_threshold;
        opts.core.render.output_gain = settings.output_gain;
        return opts;
    }
};

pub const Engine = struct {
    bank: Bank,
    core: Core,
    opts: Options,
    active: contracts.GroupMask,
    inflight: [inflight_len]Inflight = @splat(.{}),
    inflight_body: [inflight_len]InflightBody = @splat(.{}),
    callback: u64 = 0,
    /// Decisions that found no free slot or ring space. Expected 0.
    handoff_overflow: u64 = 0,
    /// Renderer reads outside a source's PCM. Expected 0; replay reports it.
    boundary_reads: u64 = 0,

    /// The search index and its selector, when body re-selection is on.
    /// Heap-allocated so the selector's pointers survive moving the engine.
    indexed: ?*Indexed = null,

    const Indexed = struct {
        collection: search.Collection,
        /// Set when the attack fragments carry real descriptors too.
        attack_index: ?*const search.Collection = null,
        selector: select.SearchSelector,
        /// Mode.units: the collection's onsets as units, and their selector.
        units: []select.UnitSelector.Unit = &.{},
        unit_selector: select.UnitSelector = undefined,
    };

    const inflight_len = 32;
    const Inflight = struct {
        live: bool = false,
        release_at: u64 = 0,
        decision: core.Decision = undefined,
    };

    const InflightBody = struct {
        live: bool = false,
        release_at: u64 = 0,
        decision: core.BodyDecision = undefined,
    };

    /// Replay and live entry point. When the collection's fragments carry
    /// real descriptors (a `features_ref`, as the importer writes them),
    /// each onset searches the attack index and body re-selection runs
    /// over lane C's exact search with lane B's `dsp.bodyQueryVector`.
    /// The three resident attacks remain the fallback for a missed
    /// attack deadline. Hand-made vector tables without features,
    /// like the tiny fixture's, leave it off: a selection then holds until
    /// the gate closes or its source ends.
    pub fn init(gpa: std.mem.Allocator, ctx: *const contracts.engine.Context) !Engine {
        var opts: Options = .performance(ctx.settings);
        var indexed: ?*Indexed = null;
        for (ctx.collection.fragments) |f| {
            if (f.kind != .body or f.features_ref < 0) continue;
            const ix = try gpa.create(Indexed);
            errdefer gpa.destroy(ix);
            ix.units = &.{};
            ix.collection = try search.Collection.build(gpa, ctx.collection.fragments, ctx.collection.manifest.sources);
            errdefer ix.collection.deinit(gpa);
            ix.selector = .{
                .collection = &ix.collection,
                .vectorFn = dsp.bodyQueryVector,
                .active = ctx.settings.active_groups,
                .continuity = ctx.settings.continuity,
            };
            ix.attack_index = for (ctx.collection.fragments) |a| {
                if (a.kind == .attack and a.features_ref >= 0) break &ix.collection;
            } else null;
            opts.body = ix.selector.selector();
            if (ctx.settings.mode == .units) {
                ix.units = try select.UnitSelector.build(gpa, ctx.collection, dsp.bodyQueryVector);
                ix.unit_selector = .{ .units = ix.units, .vectorFn = dsp.bodyQueryVector };
                opts.body = ix.unit_selector.selector();
            }
            indexed = ix;
            break;
        }
        var engine = initOptions(ctx, opts);
        engine.indexed = indexed;
        return engine;
    }

    /// The context's collection must outlive the engine: resident attacks
    /// play from its PCM in place.
    pub fn initOptions(ctx: *const contracts.engine.Context, options: Options) Engine {
        var opts = options;
        opts.core.body_hops = opts.body != null and opts.core.hold == .gate;
        return .{
            .bank = .fromCollection(ctx.collection, ctx.settings.active_groups),
            .core = .init(opts.core),
            .opts = opts,
            .active = ctx.settings.active_groups,
        };
    }

    pub fn deinit(self: *Engine, gpa: std.mem.Allocator) void {
        if (self.indexed) |ix| {
            gpa.free(ix.units);
            ix.collection.deinit(gpa);
            gpa.destroy(ix);
        }
        self.indexed = null;
    }

    pub fn processBlock(self: *Engine, block_start: Sample, input: *const [block]f32, output: *[block]f32, rec: *Recorder) void {
        // Worker results whose simulated latency has elapsed.
        for (&self.inflight) |*f| {
            if (f.live and f.release_at <= self.callback) {
                f.live = false;
                if (!self.core.decisions.push(f.decision)) self.handoff_overflow += 1;
            }
        }

        for (&self.inflight_body) |*f| {
            if (f.live and f.release_at <= self.callback) {
                f.live = false;
                if (!self.core.body_decisions.push(f.decision)) self.handoff_overflow += 1;
            }
        }

        self.core.process(&self.bank, block_start, input, output, rec);

        // The simulated worker: solve now, deliver later.
        while (self.core.jobs.pop()) |job| {
            var solved = matcher.solve(&self.bank, if (self.indexed) |ix| ix.attack_index else null, &job, self.active);
            if (self.opts.forced_resident) |index| if (index < self.bank.count) {
                solved.candidate = matcher.candidateFor(&self.bank, job.event_id, index, solved.candidate.?.retrieval_distance);
                solved.decision = matcher.decisionFor(&job, index);
            };
            rec.emit(.{ .query = solved.query });
            if (solved.candidate) |c| rec.emit(.{ .candidate = c });
            const decision = solved.decision orelse continue;
            const h = self.opts.handoff.of(job.event_id);
            if (h == 0) continue;
            const slot = for (&self.inflight) |*f| {
                if (!f.live) break f;
            } else {
                self.handoff_overflow += 1;
                continue;
            };
            slot.* = .{ .live = true, .release_at = self.callback + h, .decision = decision };
        }
        while (self.core.body_jobs.pop()) |job| {
            const selector = self.opts.body orelse continue;
            const answer = selector.select(&job);
            if (answer.query) |q| rec.emit(.{ .query = q });
            if (answer.candidate) |c| rec.emit(.{ .candidate = c });
            const h = self.opts.body_handoff.of(job.event_id);
            if (h == 0) continue;
            const slot = for (&self.inflight_body) |*f| {
                if (!f.live) break f;
            } else {
                self.handoff_overflow += 1;
                continue;
            };
            slot.* = .{ .live = true, .release_at = self.callback + h, .decision = .{
                .event_id = job.event_id,
                .attack_event = job.attack_event,
                .observation_end = job.observation_end,
                .due = job.due,
                .jump = answer.jump,
            } };
        }
        self.callback += 1;
        self.boundary_reads = self.core.stats.boundary_reads;
    }
};

/// The fake duplex device: feed `input` through an engine in 64-frame
/// blocks, input block n and output block n in the same callback.
pub fn runFake(engine: *Engine, input: []const f32, output: []f32, rec: *Recorder) void {
    std.debug.assert(input.len % block == 0 and output.len == input.len);
    var i: usize = 0;
    while (i < input.len) : (i += block) {
        rec.delivered_end = @intCast(i + block);
        engine.processBlock(@intCast(i), input[i..][0..block], output[i..][0..block], rec);
    }
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("tests.zig");
    _ = @import("tests_body.zig");
}
