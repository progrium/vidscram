//! The callback side of the instrument: onset trigger, attack scheduler
//! and renderer for one 64-frame block. No allocator, no locks, no I/O.
//!
//! Each call, in order:
//!   1. drain worker decisions; stamp each with `ready = block_start`
//!   2. start every attack due in this block at its exact sample, from the
//!      worker's decision or, if none arrived, from the preselected
//!      fallback (the callback never waits for the worker)
//!   3. render the voices, wet only
//!   4. feed the input to the trigger; when an attack prefix completes,
//!      hand a job to the worker through a preallocated ring
//!
//! A decision is matched to its pending attack by event ID. One that
//! arrives after its attack was resolved (fallback played, or cleared by
//! panic or a stream gap) is dropped and never reaches a voice.

const std = @import("std");
const contracts = @import("contracts");
const clock = @import("clock");
const t = contracts.types;
const Sample = contracts.Sample;
const Recorder = contracts.causality.Recorder;
const block = contracts.block_frames;
const bands = @import("bands.zig");
const bank_mod = @import("bank.zig");
const Bank = bank_mod.Bank;
const trigger = @import("trigger.zig");

pub const prefix_len = bank_mod.prefix_len;

/// Callback → worker: everything the matcher needs, copied out of the
/// callback's history so the worker never reads shared audio state.
pub const Job = struct {
    event_id: contracts.EventId,
    onset: Sample,
    observation_end: Sample,
    due: Sample,
    /// `delivered_end` of the callback that issued the job.
    issued_at: Sample,
    pre_len: u32,
    prefix: [prefix_len]f32,
    /// Input just before the onset, most recent last, for noise estimates.
    pre: [prefix_len]f32,
};

/// Worker → callback.
pub const Decision = struct {
    event_id: contracts.EventId,
    observation_end: Sample,
    due: Sample,
    /// Index into the resident bank.
    resident: u8,
};

pub const Render = struct {
    /// Attack ramp, at most 0.5 ms (spec §6). 12 samples = 0.25 ms.
    ramp_len: Sample = 12,
    /// Fade of the previous voice when a new attack starts, 0.5 ms.
    release_len: Sample = 24,
    /// Fade at the end of a resident's playable region, 2 ms.
    end_fade: Sample = 96,
    /// Bounded gain compensation, ±12 dB.
    min_gain: f32 = 0.25,
    max_gain: f32 = 4.0,
    output_gain: f32 = 1.0,

    /// Attack ramp and end fade for sample `pos` of a `len`-sample voice.
    pub fn shape(r: Render, pos: Sample, len: Sample) f32 {
        var g: f32 = 1;
        if (pos < r.ramp_len) g = @as(f32, @floatFromInt(pos + 1)) / @as(f32, @floatFromInt(r.ramp_len));
        const left = len - pos;
        if (left <= r.end_fade) g *= @as(f32, @floatFromInt(left)) / @as(f32, @floatFromInt(r.end_fade));
        return g;
    }

    /// Gain of a released voice `since` samples after its release began.
    pub fn release(r: Render, since: Sample) f32 {
        return @as(f32, @floatFromInt(r.release_len - 1 - since)) / @as(f32, @floatFromInt(r.release_len));
    }

    /// Level-following gain for one hit: input prefix peak over the
    /// resident's prefix peak, bounded.
    pub fn hitGain(r: Render, input_peak: f32, resident_peak: f32) f32 {
        return @max(r.min_gain, @min(r.max_gain, input_peak / resident_peak));
    }

    pub fn voiceSample(pcm: f32, gain: f32, env: f32) f32 {
        return pcm * (gain * env);
    }

    pub fn finish(r: Render, mixed: f32) f32 {
        return @max(-1.0, @min(1.0, mixed * r.output_gain));
    }
};

pub const Config = struct {
    /// The onset is moved back from the trigger's threshold crossing by
    /// at most this many samples (0.67 ms).
    max_backtrack: Sample = 32,
    /// Backtracking stops below this fraction of the gate threshold, or
    /// below twice the noise floor if that is higher.
    backtrack_gate: f32 = 0.125,
    schedule: clock.Schedule = .{},
    trigger: trigger.Config = .{},
    render: Render = .{},
};

pub const Stats = struct {
    callbacks: u64 = 0,
    onsets: u64 = 0,
    /// Attacks that played the worker's decision at the due sample.
    attacks_on_time: u64 = 0,
    /// Attacks that played the preselected fallback at the due sample.
    fallbacks: u64 = 0,
    /// Attacks with nothing to play (empty bank).
    no_candidate: u64 = 0,
    /// Decisions dropped because their event was already resolved.
    stale_decisions: u64 = 0,
    /// Jobs not handed over because the ring was full.
    jobs_dropped: u64 = 0,
    /// Pending attacks discarded by a stream gap or panic.
    cleared: u64 = 0,
    gaps: u64 = 0,
    /// Renderer reads refused because they fell outside the resident's
    /// playable region. Expected 0.
    boundary_reads: u64 = 0,
    /// A releasing voice was cut short by a third attack. Expected 0.
    voice_steals: u64 = 0,
    /// Smallest and largest `due - ready` over decisions that played.
    min_slack: Sample = std.math.maxInt(Sample),
    max_slack: Sample = std.math.minInt(Sample),
};

const history_len = 1024;
const max_pending = 8;

const Pending = struct {
    state: enum { free, collecting, waiting, scheduled } = .free,
    event_id: contracts.EventId = 0,
    onset: Sample = 0,
    observation_end: Sample = 0,
    due: Sample = 0,
    ready: Sample = 0,
    input_peak: f32 = 0,
    fallback: ?u8 = null,
    resident: u8 = 0,
};

const Voice = struct {
    active: bool = false,
    event_id: contracts.EventId = 0,
    observation_end: Sample = 0,
    ready: Sample = 0,
    resident: u8 = 0,
    gain: f32 = 0,
    /// Next sample of the resident to play.
    pos: Sample = 0,
    /// Samples since release began, or null while held.
    released: ?Sample = null,
};

pub const JobRing = contracts.Ring(Job, 8);
pub const DecisionRing = contracts.Ring(Decision, 16);

pub const Core = struct {
    cfg: Config,
    counter: clock.Counter = .{},
    trig: trigger.Trigger,
    history: [history_len]f32 = @splat(0),
    /// Samples delivered since the last gap; limits how far back history
    /// may be read.
    history_valid: Sample = 0,
    pending: [max_pending]Pending = @splat(.{}),
    voices: [2]Voice = @splat(.{}),
    next_event_id: contracts.EventId = 1,
    jobs: JobRing = .{},
    decisions: DecisionRing = .{},
    panic_requested: std.atomic.Value(bool) = .init(false),
    stats: Stats = .{},

    pub fn init(cfg: Config) Core {
        return .{ .cfg = cfg, .trig = .{ .cfg = cfg.trigger } };
    }

    /// Operator panic: ramp output down and clear scheduled selections.
    /// Safe from any thread; takes effect at the next callback.
    pub fn panic(self: *Core) void {
        self.panic_requested.store(true, .release);
    }

    pub fn process(self: *Core, bank: *const Bank, block_start: Sample, input: *const [block]f32, output: *[block]f32, rec: *Recorder) void {
        self.stats.callbacks += 1;
        if (self.counter.advance(block_start) == .gap) {
            self.stats.gaps += 1;
            self.trig.reset();
            self.history_valid = 0;
            self.clearPending(block_start, rec, .stale_event);
        }
        if (self.panic_requested.swap(false, .acq_rel)) {
            self.clearPending(block_start, rec, .panic);
            for (&self.voices) |*v| if (v.active and v.released == null) {
                v.released = 0;
                rec.emit(.{ .render = fadeEvent(bank, v.*, block_start, .panic) });
            };
        }

        self.drain(block_start, rec);
        self.render(bank, block_start, output, rec);
        self.listen(bank, block_start, input);
    }

    // -- 1. decisions ------------------------------------------------------

    fn drain(self: *Core, block_start: Sample, rec: *Recorder) void {
        while (self.decisions.pop()) |d| {
            const p = self.findPending(d.event_id) orelse {
                // Resolved already: its fallback played, or it was cleared.
                self.stats.stale_decisions += 1;
                rec.emit(.{ .render = .{
                    .event_id = d.event_id,
                    .observation_end = d.observation_end,
                    .ready_sample = block_start,
                    .due_sample = d.due,
                    .actual_sample = -1,
                    .source_id = 0,
                    .transition = .dropped,
                    .fallback = .stale_event,
                    .source_cursor = 0,
                    .gain = 0,
                } });
                continue;
            };
            // A pending attack is resolved in the block that holds its due
            // sample, so finding it means due >= block_start: on time.
            std.debug.assert(p.state == .waiting and p.due >= block_start);
            p.state = .scheduled;
            p.resident = d.resident;
            p.ready = block_start;
        }
    }

    fn findPending(self: *Core, id: contracts.EventId) ?*Pending {
        for (&self.pending) |*p| if (p.state == .waiting and p.event_id == id) return p;
        return null;
    }

    fn clearPending(self: *Core, block_start: Sample, rec: *Recorder, why: contracts.Fallback) void {
        for (&self.pending) |*p| {
            if (p.state == .free) continue;
            self.stats.cleared += 1;
            // A collecting attack has no query yet; it leaves no record.
            if (p.state != .collecting) rec.emit(.{ .render = .{
                .event_id = p.event_id,
                .observation_end = p.observation_end,
                .ready_sample = block_start,
                .due_sample = p.due,
                .actual_sample = -1,
                .source_id = 0,
                .transition = .dropped,
                .fallback = why,
                .source_cursor = 0,
                .gain = 0,
            } });
            p.state = .free;
        }
    }

    // -- 2 and 3. schedule and render ---------------------------------------

    fn render(self: *Core, bank: *const Bank, block_start: Sample, output: *[block]f32, rec: *Recorder) void {
        const r = self.cfg.render;
        for (output, 0..) |*out, i| {
            const now = block_start + @as(Sample, @intCast(i));
            for (&self.pending) |*p| {
                if ((p.state == .waiting or p.state == .scheduled) and p.due == now) self.startAttack(bank, p, block_start, rec);
            }
            var mixed: f32 = 0;
            for (&self.voices) |*v| {
                if (!v.active) continue;
                const res = bank.residents[v.resident];
                var env = r.shape(v.pos, res.len);
                if (v.released) |since| {
                    env *= r.release(since);
                    v.released = since + 1;
                } else if (res.len - v.pos == r.end_fade) {
                    rec.emit(.{ .render = fadeEvent(bank, v.*, now, if (res.hits_boundary) .source_boundary else .none) });
                }
                // A voice only ever reads inside its resident's playable
                // region, which ends at or before its source's pcm_end.
                if (v.pos < 0 or v.pos >= res.len) {
                    self.stats.boundary_reads += 1;
                    v.active = false;
                    continue;
                }
                mixed += Render.voiceSample(bank.sample(v.resident, v.pos), v.gain, env);
                v.pos += 1;
                if (v.pos == res.len or (v.released != null and v.released.? == r.release_len)) v.active = false;
            }
            out.* = r.finish(mixed);
        }
    }

    fn startAttack(self: *Core, bank: *const Bank, p: *Pending, block_start: Sample, rec: *Recorder) void {
        const decided = p.state == .scheduled;
        const choice: ?u8 = if (decided) p.resident else p.fallback;
        const ready = if (decided) p.ready else block_start;
        defer p.state = .free;
        const index = choice orelse {
            self.stats.no_candidate += 1;
            rec.emit(.{ .render = .{
                .event_id = p.event_id,
                .observation_end = p.observation_end,
                .ready_sample = ready,
                .due_sample = p.due,
                .actual_sample = -1,
                .source_id = 0,
                .transition = .dropped,
                .fallback = .no_candidate,
                .source_cursor = 0,
                .gain = 0,
            } });
            return;
        };
        const res = bank.residents[index];
        const gain = self.cfg.render.hitGain(p.input_peak, res.peak);

        // The sounding voice moves to the release slot and fades.
        if (self.voices[0].active) {
            if (self.voices[1].active) self.stats.voice_steals += 1;
            self.voices[1] = self.voices[0];
            if (self.voices[1].released == null) self.voices[1].released = 0;
        }
        self.voices[0] = .{
            .active = true,
            .event_id = p.event_id,
            .observation_end = p.observation_end,
            .ready = ready,
            .resident = index,
            .gain = gain,
        };
        if (decided) {
            self.stats.attacks_on_time += 1;
            self.stats.min_slack = @min(self.stats.min_slack, p.due - ready);
            self.stats.max_slack = @max(self.stats.max_slack, p.due - ready);
        } else self.stats.fallbacks += 1;
        rec.emit(.{ .render = .{
            .event_id = p.event_id,
            .observation_end = p.observation_end,
            .ready_sample = ready,
            .due_sample = p.due,
            .actual_sample = p.due,
            .source_id = res.source_id,
            .transition = .attack,
            .fallback = if (decided) .none else .attack_deadline,
            .source_cursor = res.source_sample,
            .gain = gain,
        } });
    }

    fn fadeEvent(bank: *const Bank, v: Voice, at: Sample, why: contracts.Fallback) contracts.RenderEvent {
        const res = bank.residents[v.resident];
        return .{
            .event_id = v.event_id,
            .observation_end = v.observation_end,
            .ready_sample = v.ready,
            .due_sample = at,
            .actual_sample = at,
            .source_id = res.source_id,
            .transition = .fade_out,
            .fallback = why,
            .source_cursor = res.source_sample + v.pos,
            .gain = v.gain,
        };
    }

    // -- 4. input ----------------------------------------------------------

    fn listen(self: *Core, bank: *const Bank, block_start: Sample, input: *const [block]f32) void {
        const delivered = block_start + block;
        for (input, 0..) |s, i| self.history[@intCast(@mod(block_start + @as(Sample, @intCast(i)), history_len))] = s;
        self.history_valid += block;

        const edge_level = @max(2 * self.trig.floor, self.cfg.backtrack_gate * self.cfg.trigger.gate_threshold);
        if (self.trig.process(block_start, input)) |crossing| {
            self.stats.onsets += 1;
            // Backtrack from the threshold crossing to the rising edge: the
            // first sample of the run that stands clear of the noise floor.
            var onset = crossing;
            const oldest = @max(crossing - self.cfg.max_backtrack, delivered - self.history_valid);
            while (onset > oldest and @abs(self.history[@intCast(@mod(onset - 1, history_len))]) > edge_level) onset -= 1;
            if (self.freeSlot()) |p| {
                p.* = .{
                    .state = .collecting,
                    .event_id = self.next_event_id,
                    .onset = onset,
                    .observation_end = self.cfg.schedule.observationEnd(onset),
                    .due = self.cfg.schedule.due(onset),
                };
                self.next_event_id += 1;
            } else self.stats.jobs_dropped += 1;
        }

        for (&self.pending) |*p| {
            if (p.state != .collecting or p.observation_end > delivered) continue;
            var job: Job = .{
                .event_id = p.event_id,
                .onset = p.onset,
                .observation_end = p.observation_end,
                .due = p.due,
                .issued_at = delivered,
                .pre_len = 0,
                .prefix = undefined,
                .pre = @splat(0),
            };
            var peak: f32 = 0;
            for (&job.prefix, 0..) |*d, i| {
                d.* = self.history[@intCast(@mod(p.onset + @as(Sample, @intCast(i)), history_len))];
                peak = @max(peak, @abs(d.*));
            }
            // History before the onset that is still in the ring and was
            // delivered since the last gap.
            const before = @min(@as(Sample, prefix_len), self.history_valid - (delivered - p.onset));
            if (before > 0) {
                job.pre_len = @intCast(before);
                for (job.pre[0..job.pre_len], 0..) |*d, i| {
                    d.* = self.history[@intCast(@mod(p.onset - before + @as(Sample, @intCast(i)), history_len))];
                }
            }
            p.input_peak = peak;
            p.fallback = bank.fallbackFor(bands.dominant(&job.prefix));
            p.state = .waiting;
            if (!self.jobs.push(job)) self.stats.jobs_dropped += 1;
        }
    }

    fn freeSlot(self: *Core) ?*Pending {
        for (&self.pending) |*p| if (p.state == .free) return p;
        return null;
    }
};
