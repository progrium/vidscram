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
//! With `hold = .gate` the voice follows the performer: it keeps reading
//! its source until the input gate closes (hysteresis, 20 ms release), its
//! gain follows the input envelope within ±12 dB, and body decisions every
//! 240 samples either continue it or cut to another source position with
//! a 2 ms crossfade placed by a ±1 ms seam search. A body decision that
//! arrives after its due sample is dropped and the current audio goes on.
//! With `hold = .resident` (spike A1) a voice plays its resident's
//! recorded length at a fixed gain, so the output is a pure function of
//! the render events.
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
    /// A position found by searching the attack index; plays instead of
    /// the resident when set.
    found: ?Found = null,

    pub const Found = struct {
        source_id: contracts.SourceId,
        source_sample: Sample,
        /// Peak magnitude of the 168 samples from the edge, linear.
        peak: f32,
    };
};

/// Longest input history a body job carries (dsp.body.history_max, 50 ms).
pub const body_history: usize = 2400;

/// Callback → worker, every body hop while the gate is open.
pub const BodyJob = struct {
    event_id: contracts.EventId,
    /// The attack whose voice this decision is about.
    attack_event: contracts.EventId,
    onset: Sample,
    observation_end: Sample,
    due: Sample,
    issued_at: Sample,
    /// Where the current selection will be playing at `due`, when the
    /// attack's voice is already sounding.
    continuation: ?BodyDecision.Target,
    /// Valid samples at the end of `samples`: input from the onset (or
    /// the last 50 ms) up to the observation end.
    len: u32,
    samples: [body_history]f32,

    pub fn history(job: *const BodyJob) []const f32 {
        return job.samples[body_history - job.len ..];
    }
};

/// Worker → callback.
pub const BodyDecision = struct {
    event_id: contracts.EventId,
    attack_event: contracts.EventId,
    observation_end: Sample,
    due: Sample,
    /// Cut to this position; null keeps the current selection.
    jump: ?Target = null,

    pub const Target = struct { source_id: contracts.SourceId, source_sample: Sample };
};

pub const Hold = enum {
    /// A voice plays its resident's recorded length at a fixed gain.
    resident,
    /// A voice plays until the input gate closes or its source ends, and
    /// its gain follows the input envelope.
    gate,
};

pub const Render = struct {
    /// Attack ramp, at most 0.5 ms (spec §6). 12 samples = 0.25 ms.
    ramp_len: Sample = 12,
    /// Fade of the previous voice when a new attack starts, 0.5 ms.
    release_len: Sample = 24,
    /// Fade at the end of a resident's playable region, 2 ms.
    end_fade: Sample = 96,
    /// Bounds of the level-following gain: -48 dB to +18 dB. A mic sits
    /// 20 to 30 dB under a mastered source, so tighter bounds pin the gain
    /// to one end and the output stops following the performer's level.
    min_gain: f32 = 1.0 / 256.0,
    max_gain: f32 = 8.0,
    /// Output peak level for input at its own recent peak. The gain maps
    /// the input envelope, relative to `Core.input_ref`, onto this level.
    level_ref: f32 = 0.25,
    output_gain: f32 = 1.0,
    /// Crossfade on a body cut, 2 ms.
    crossfade_len: Sample = 96,
    /// The cut position may move by up to ±1 ms to match the waveform.
    seam_radius: Sample = 48,
    /// Samples compared at each candidate seam.
    seam_window: Sample = 32,
    /// Fade when the gate closes, 20 ms.
    gate_release: Sample = 960,
    /// Per-sample smoothing of the envelope-following gain (5 ms).
    follow_coef: f32 = 1.0 / 240.0,
    /// The same when the gain falls (1 ms).
    follow_down_coef: f32 = 1.0 / 48.0,
    /// Per-sample decay of the played source's envelope, exp(-1/480).
    source_env_decay: f32 = 0.99791884,

    /// Attack ramp and end fade for sample `pos` of a `len`-sample voice.
    pub fn shape(r: Render, pos: Sample, len: Sample) f32 {
        return r.shapeWith(pos, len, r.ramp_len);
    }

    pub fn shapeWith(r: Render, pos: Sample, len: Sample, ramp_len: Sample) f32 {
        var g: f32 = 1;
        if (pos < ramp_len) g = @as(f32, @floatFromInt(pos + 1)) / @as(f32, @floatFromInt(ramp_len));
        const left = len - pos;
        if (left <= r.end_fade) g *= @as(f32, @floatFromInt(left)) / @as(f32, @floatFromInt(r.end_fade));
        return g;
    }

    /// Gain of a released voice `since` samples after its release began.
    pub fn release(r: Render, since: Sample) f32 {
        return fade(r.release_len, since);
    }

    /// Gain of a `len`-sample linear fade-out, `since` samples in.
    pub fn fade(len: Sample, since: Sample) f32 {
        return @as(f32, @floatFromInt(len - 1 - since)) / @as(f32, @floatFromInt(len));
    }

    /// Level-following gain. The input level is normalized by the input's
    /// recent peak `input_ref`, so the mic gain does not matter, and then
    /// followed at half strength in dB around `level_ref`, over the
    /// source's own level, bounded.
    pub fn followGain(r: Render, input_level: f32, input_ref: f32, source_level: f32) f32 {
        // Square root: the output moves by half the input's change in dB.
        // Loudness stays a light cue; the match itself ignores it.
        const rel = @sqrt(@min(1.0, input_level / input_ref));
        return @max(r.min_gain, @min(r.max_gain, r.level_ref * rel / @max(source_level, 1e-4)));
    }

    /// Level-following gain for one hit, from the input prefix peak and
    /// the resident's prefix peak.
    pub fn hitGain(r: Render, input_peak: f32, input_ref: f32, resident_peak: f32) f32 {
        return r.followGain(input_peak, input_ref, resident_peak);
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
    hold: Hold = .resident,
    /// Issue a body job every `body_hop` samples while the gate is open.
    /// Needs `hold = .gate` and a worker that answers body jobs.
    body_hops: bool = false,
    /// The gate closes when the input envelope falls below this fraction
    /// of the trigger threshold (hysteresis).
    gate_close_ratio: f32 = 0.5,
    /// Per-sample decay of the gate's input envelope, exp(-1/240): 5 ms.
    gate_env_decay: f32 = 0.99584199,
    /// Per-sample decay of the input envelope the gain follows; the same
    /// follower as `Render.source_env_decay` so the two are comparable.
    follow_env_decay: f32 = 0.99791884,
    /// Per-sample decay of the input's reference peak, exp(-1/144000):
    /// a 3 s time constant, so a phrase's loud and soft parts keep their
    /// difference while the mic's overall level is normalized away.
    input_ref_decay: f32 = 0.99999306,
    /// The reference never falls below this, so near-silence is not
    /// raised to full level.
    input_ref_min: f32 = 0.02,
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
    gate_closes: u64 = 0,
    body_jobs: u64 = 0,
    body_continues: u64 = 0,
    body_cuts: u64 = 0,
    /// Body decisions that arrived after their due sample and were dropped.
    late_bodies: u64 = 0,
    /// Body decisions for a voice that was no longer the sounding one.
    stale_bodies: u64 = 0,
    /// Cuts refused because the target was too close to its source's end.
    boundary_cuts: u64 = 0,
    /// A fading voice was cut short to make room. Expected 0.
    voice_steals: u64 = 0,
    /// Smallest and largest `due - ready` over decisions that played.
    min_slack: Sample = std.math.maxInt(Sample),
    max_slack: Sample = std.math.minInt(Sample),
};

const history_len = 4096;
const max_scheduled_bodies = 8;
const input_delay_blocks: usize = @intCast(@divExact(t.schedule_offset, block));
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
    found: ?Decision.Found = null,
};

const Voice = struct {
    active: bool = false,
    /// The decision that started this voice (attack or body cut).
    event_id: contracts.EventId = 0,
    /// The attack this voice descends from; body decisions name it.
    attack_event: contracts.EventId = 0,
    observation_end: Sample = 0,
    ready: Sample = 0,
    source_id: contracts.SourceId = 0,
    /// Collection PCM index and source sample of `pos == 0`.
    pcm_index: usize = 0,
    start_cursor: Sample = 0,
    /// Next sample to play, counted from the start.
    pos: Sample = 0,
    /// The voice ends here, with a short fade.
    limit: Sample = 0,
    /// `limit` is the end of the source.
    boundary: bool = false,
    ramp_len: Sample = 0,
    gain: f32 = 0,
    /// Peak envelope of the source samples played, for envelope following.
    source_env: f32 = 0,
    /// Samples since the fade-out began, or null while held.
    released: ?Sample = null,
    fade_len: Sample = 0,

    fn cursor(v: Voice) Sample {
        return v.start_cursor + v.pos;
    }

    fn held(v: Voice) bool {
        return v.active and v.released == null;
    }
};

const ScheduledBody = struct {
    live: bool = false,
    ready: Sample = 0,
    decision: BodyDecision = undefined,
};

pub const JobRing = contracts.Ring(Job, 8);
pub const DecisionRing = contracts.Ring(Decision, 16);
pub const BodyJobRing = contracts.Ring(BodyJob, 4);
pub const BodyDecisionRing = contracts.Ring(BodyDecision, 8);

pub const Core = struct {
    cfg: Config,
    counter: clock.Counter = .{},
    trig: trigger.Trigger,
    history: [history_len]f32 = @splat(0),
    /// Samples delivered since the last gap; limits how far back history
    /// may be read.
    history_valid: Sample = 0,
    pending: [max_pending]Pending = @splat(.{}),
    /// voices[0] is the sounding voice; the rest are fading out.
    voices: [3]Voice = @splat(.{}),
    next_event_id: contracts.EventId = 1,
    jobs: JobRing = .{},
    decisions: DecisionRing = .{},
    body_jobs: BodyJobRing = .{},
    body_decisions: BodyDecisionRing = .{},
    bodies: [max_scheduled_bodies]ScheduledBody = @splat(.{}),
    /// Gate: input envelope, state, and the output sample at which a
    /// close takes effect (the close time plus the schedule offset).
    gate_env: f32 = 0,
    gate_open: bool = false,
    gate_close_due: ?Sample = null,
    /// Body hop state for the latest onset.
    hop_attack: contracts.EventId = 0,
    hop_onset: Sample = 0,
    hop_next: ?Sample = null,
    /// Input envelope at the end of each recent block, most recent last.
    follow_env: f32 = 0,
    /// Slowly decaying peak of the input: the level the input's envelope
    /// is measured against.
    input_ref: f32 = 0,
    input_peaks: [input_delay_blocks + 1]f32 = @splat(0),
    panic_requested: std.atomic.Value(bool) = .init(false),
    stats: Stats = .{},

    fn inputRef(self: *const Core) f32 {
        return @max(self.input_ref, self.cfg.input_ref_min);
    }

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
            self.gate_open = false;
            self.gate_env = 0;
            self.hop_next = null;
            self.input_peaks = @splat(0);
            self.follow_env = 0;
            self.input_ref = 0;
        }
        if (self.panic_requested.swap(false, .acq_rel)) {
            self.clearPending(block_start, rec, .panic);
            for (&self.bodies) |*b| b.live = false;
            self.gate_close_due = null;
            self.hop_next = null;
            for (&self.voices) |*v| if (v.held()) {
                v.released = 0;
                v.fade_len = self.cfg.render.release_len;
                rec.emit(.{ .render = fadeEvent(v.*, block_start, .panic) });
            };
        }

        self.drain(block_start, rec);
        self.drainBodies(block_start, rec);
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
            p.found = d.found;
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
        const follow = self.cfg.hold == .gate;
        // Input envelope at the end of the block 384 samples back: the
        // input this output block answers.
        const input_level = self.input_peaks[self.input_peaks.len - input_delay_blocks];
        for (output, 0..) |*out, i| {
            const now = block_start + @as(Sample, @intCast(i));
            for (&self.pending) |*p| {
                if ((p.state == .waiting or p.state == .scheduled) and p.due == now) self.startAttack(bank, p, block_start, rec);
            }
            for (&self.bodies) |*b| {
                if (b.live and b.decision.due == now) {
                    b.live = false;
                    self.applyBody(bank, b.*, now, rec);
                }
            }
            if (self.gate_close_due) |due| if (due == now) {
                self.gate_close_due = null;
                const v = &self.voices[0];
                if (v.held()) {
                    v.released = 0;
                    v.fade_len = r.gate_release;
                    self.stats.gate_closes += 1;
                    rec.emit(.{ .render = fadeEvent(v.*, now, .none) });
                }
            };
            var mixed: f32 = 0;
            for (&self.voices) |*v| {
                if (!v.active) continue;
                // A voice only ever reads inside its playable region, which
                // ends at or before its source's pcm_end.
                if (v.pos < 0 or v.pos >= v.limit or v.pcm_index + @as(usize, @intCast(v.pos)) >= bank.pcm.len) {
                    self.stats.boundary_reads += 1;
                    v.active = false;
                    continue;
                }
                var env = r.shapeWith(v.pos, v.limit, v.ramp_len);
                if (v.released) |since| {
                    env *= Render.fade(v.fade_len, since);
                    v.released = since + 1;
                } else if (v.limit - v.pos == r.end_fade) {
                    rec.emit(.{ .render = fadeEvent(v.*, now, if (v.boundary) .source_boundary else .none) });
                }
                const pcm = bank_mod.toFloat(bank.pcm[v.pcm_index + @as(usize, @intCast(v.pos))]);
                if (follow) {
                    v.source_env = @max(@abs(pcm), v.source_env * r.source_env_decay);
                    if (v.released == null) {
                        const target = r.followGain(input_level, self.inputRef(), v.source_env);
                        // Down in about 1 ms, so a loud source transient after
                        // a quiet stretch does not clip; up in about 5 ms.
                        const coef = if (target < v.gain) r.follow_down_coef else r.follow_coef;
                        v.gain += coef * (target - v.gain);
                    }
                }
                mixed += Render.voiceSample(pcm, v.gain, env);
                v.pos += 1;
                if (v.pos == v.limit or (v.released != null and v.released.? == v.fade_len)) v.active = false;
            }
            out.* = r.finish(mixed);
        }
    }

    /// Move the sounding voice to a fading slot with a `len`-sample fade.
    fn retire(self: *Core, len: Sample) void {
        if (!self.voices[0].active) return;
        var slot: usize = 1;
        if (self.voices[1].active) {
            slot = 2;
            if (self.voices[2].active) {
                self.stats.voice_steals += 1;
                slot = 1;
            }
        }
        self.voices[slot] = self.voices[0];
        self.voices[0].active = false;
        if (self.voices[slot].released == null) {
            self.voices[slot].released = 0;
            self.voices[slot].fade_len = len;
        }
    }

    // -- body decisions ----------------------------------------------------

    fn drainBodies(self: *Core, block_start: Sample, rec: *Recorder) void {
        while (self.body_decisions.pop()) |d| {
            if (d.due < block_start) {
                // Late: the current audio simply continued.
                self.stats.late_bodies += 1;
                rec.emit(.{ .render = droppedBody(d, block_start, .body_deadline) });
                continue;
            }
            const slot = for (&self.bodies) |*b| {
                if (!b.live) break b;
            } else {
                self.stats.jobs_dropped += 1;
                continue;
            };
            slot.* = .{ .live = true, .ready = block_start, .decision = d };
        }
    }

    fn droppedBody(d: BodyDecision, ready: Sample, why: contracts.Fallback) contracts.RenderEvent {
        return .{
            .event_id = d.event_id,
            .observation_end = d.observation_end,
            .ready_sample = ready,
            .due_sample = d.due,
            .actual_sample = -1,
            .source_id = if (d.jump) |j| j.source_id else 0,
            .transition = .dropped,
            .fallback = why,
            .source_cursor = if (d.jump) |j| j.source_sample else 0,
            .gain = 0,
        };
    }

    fn applyBody(self: *Core, bank: *const Bank, b: ScheduledBody, now: Sample, rec: *Recorder) void {
        const r = self.cfg.render;
        const d = b.decision;
        const old = self.voices[0];
        // The decision is about one attack's voice; if that voice is gone
        // or fading, the decision is stale.
        if (!old.held() or old.attack_event != d.attack_event) {
            self.stats.stale_bodies += 1;
            rec.emit(.{ .render = droppedBody(d, b.ready, .stale_event) });
            return;
        }
        const jump = d.jump orelse {
            self.stats.body_continues += 1;
            rec.emit(.{ .render = .{
                .event_id = d.event_id,
                .observation_end = d.observation_end,
                .ready_sample = b.ready,
                .due_sample = d.due,
                .actual_sample = now,
                .source_id = old.source_id,
                .transition = .@"continue",
                .fallback = .none,
                .source_cursor = old.cursor(),
                .gain = old.gain,
            } });
            return;
        };
        const src = bank.source(jump.source_id) orelse {
            rec.emit(.{ .render = droppedBody(d, b.ready, .no_candidate) });
            return;
        };
        // Seam search: within ±1 ms of the proposed position, the place
        // whose next samples best match what the old voice is about to play.
        const lo = @max(0, jump.source_sample - r.seam_radius);
        const hi = @min(src.len() - 2 * r.crossfade_len, jump.source_sample + r.seam_radius);
        if (hi < lo) {
            self.stats.boundary_cuts += 1;
            rec.emit(.{ .render = droppedBody(d, b.ready, .source_boundary) });
            return;
        }
        const window: usize = @intCast(@min(r.seam_window, old.limit - old.pos));
        const out_pcm = bank.pcm[old.pcm_index + @as(usize, @intCast(old.pos)) ..][0..window];
        const src_start: usize = @intCast(src.pcm_start);
        var best = @min(hi, @max(lo, jump.source_sample));
        var best_cost: i64 = std.math.maxInt(i64);
        var cand = lo;
        while (cand <= hi) : (cand += 1) {
            const in_pcm = bank.pcm[src_start + @as(usize, @intCast(cand)) ..][0..window];
            var cost: i64 = 0;
            for (out_pcm, in_pcm) |a, c| {
                const diff = @as(i64, a) - @as(i64, c);
                cost += diff * diff;
            }
            // Ties go to the position closest to the proposal, then earlier.
            const closer = @abs(cand - jump.source_sample) < @abs(best - jump.source_sample);
            if (cost < best_cost or (cost == best_cost and closer)) {
                best_cost = cost;
                best = cand;
            }
        }

        self.retire(r.crossfade_len);
        self.voices[0] = .{
            .active = true,
            .event_id = d.event_id,
            .attack_event = d.attack_event,
            .observation_end = d.observation_end,
            .ready = b.ready,
            .source_id = jump.source_id,
            .pcm_index = src_start + @as(usize, @intCast(best)),
            .start_cursor = best,
            .limit = src.len() - best,
            .boundary = true,
            .ramp_len = r.crossfade_len,
            .gain = old.gain,
            .source_env = old.source_env,
        };
        self.stats.body_cuts += 1;
        rec.emit(.{ .render = .{
            .event_id = d.event_id,
            .observation_end = d.observation_end,
            .ready_sample = b.ready,
            .due_sample = d.due,
            .actual_sample = now,
            .source_id = jump.source_id,
            .transition = .crossfade,
            .fallback = .none,
            .source_cursor = best,
            .gain = old.gain,
        } });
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
        // Where to play from: the searched position if the worker found
        // one, else the resident (the worker's or the fallback).
        const res = bank.residents[index];
        const gated = self.cfg.hold == .gate;
        var start: struct { source_id: contracts.SourceId, cursor: Sample, pcm_index: usize, limit: Sample, boundary: bool, peak: f32 } = .{
            .source_id = res.source_id,
            .cursor = res.source_sample,
            .pcm_index = res.pcm_index,
            .limit = if (gated) res.to_source_end else res.len,
            .boundary = gated or res.hits_boundary,
            .peak = res.peak,
        };
        if (decided) if (p.found) |f| if (bank.source(f.source_id)) |src| {
            if (f.source_sample >= 0 and f.source_sample + prefix_len <= src.len() and f.peak > 0) start = .{
                .source_id = f.source_id,
                .cursor = f.source_sample,
                .pcm_index = @intCast(src.pcm_start + f.source_sample),
                .limit = src.len() - f.source_sample,
                .boundary = true,
                .peak = f.peak,
            };
        };
        const gain = self.cfg.render.hitGain(p.input_peak, self.inputRef(), start.peak);

        // The sounding voice moves to a fading slot.
        self.retire(self.cfg.render.release_len);
        self.voices[0] = .{
            .active = true,
            .event_id = p.event_id,
            .attack_event = p.event_id,
            .observation_end = p.observation_end,
            .ready = ready,
            .source_id = start.source_id,
            .pcm_index = start.pcm_index,
            .start_cursor = start.cursor,
            .limit = start.limit,
            .boundary = start.boundary,
            .ramp_len = self.cfg.render.ramp_len,
            .gain = gain,
            .source_env = start.peak,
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
            .source_id = start.source_id,
            .transition = .attack,
            .fallback = if (decided) .none else .attack_deadline,
            .source_cursor = start.cursor,
            .gain = gain,
        } });
    }

    fn fadeEvent(v: Voice, at: Sample, why: contracts.Fallback) contracts.RenderEvent {
        return .{
            .event_id = v.event_id,
            .observation_end = v.observation_end,
            .ready_sample = v.ready,
            .due_sample = at,
            .actual_sample = at,
            .source_id = v.source_id,
            .transition = .fade_out,
            .fallback = why,
            .source_cursor = v.cursor(),
            .gain = v.gain,
        };
    }

    // -- 4. input ----------------------------------------------------------

    fn listen(self: *Core, bank: *const Bank, block_start: Sample, input: *const [block]f32) void {
        const delivered = block_start + block;
        for (input, 0..) |s, i| self.history[@intCast(@mod(block_start + @as(Sample, @intCast(i)), history_len))] = s;
        self.history_valid += block;

        const edge_level = @max(2 * self.trig.floor, self.cfg.backtrack_gate * self.cfg.trigger.gate_threshold);
        // Input envelope per block for envelope following.
        for (input) |x| {
            self.follow_env = @max(@abs(x), self.follow_env * self.cfg.follow_env_decay);
            self.input_ref = @max(@abs(x), self.input_ref * self.cfg.input_ref_decay);
        }
        std.mem.copyForwards(f32, self.input_peaks[0 .. self.input_peaks.len - 1], self.input_peaks[1..]);
        self.input_peaks[self.input_peaks.len - 1] = self.follow_env;
        const close_level = self.cfg.gate_close_ratio * self.trig.threshold();

        const crossed = self.trig.process(block_start, input);
        if (crossed != null) {
            self.gate_open = true;
            self.gate_close_due = null;
        }
        if (self.cfg.hold == .gate) for (input, 0..) |x, i| {
            self.gate_env = @max(@abs(x), self.gate_env * self.cfg.gate_env_decay);
            const at = block_start + @as(Sample, @intCast(i));
            if (self.gate_open and self.gate_env < close_level and (crossed == null or at > crossed.?)) {
                self.gate_open = false;
                self.gate_close_due = at + self.cfg.schedule.offset;
                self.hop_next = null;
            }
        };

        if (crossed) |crossing| {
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
                if (self.cfg.body_hops and self.cfg.hold == .gate) {
                    self.hop_attack = p.event_id;
                    self.hop_onset = onset;
                    self.hop_next = onset + t.body_hop;
                }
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

        // Body hops: one job per 240 samples of sustained input.
        while (self.hop_next) |obs| {
            if (obs > delivered) break;
            self.hop_next = obs + t.body_hop;
            var job: BodyJob = .{
                .event_id = self.next_event_id,
                .attack_event = self.hop_attack,
                .onset = self.hop_onset,
                .observation_end = obs,
                .due = self.cfg.schedule.due(obs),
                .issued_at = delivered,
                .continuation = null,
                .len = 0,
                .samples = @splat(0),
            };
            self.next_event_id += 1;
            // Output for this block is rendered, so the voice's cursor is
            // the sample that plays at `delivered`.
            const v = self.voices[0];
            if (v.held() and v.attack_event == self.hop_attack) {
                job.continuation = .{ .source_id = v.source_id, .source_sample = v.cursor() + (job.due - delivered) };
            }
            const want = @min(@as(Sample, body_history), obs - self.hop_onset);
            const have = @min(want, self.history_valid - (delivered - obs));
            job.len = @intCast(@max(0, have));
            for (job.samples[body_history - job.len ..], 0..) |*d, i| {
                d.* = self.history[@intCast(@mod(obs - @as(Sample, job.len) + @as(Sample, @intCast(i)), history_len))];
            }
            self.stats.body_jobs += 1;
            if (!self.body_jobs.push(job)) self.stats.jobs_dropped += 1;
        }
    }

    fn freeSlot(self: *Core) ?*Pending {
        for (&self.pending) |*p| if (p.state == .free) return p;
        return null;
    }
};
