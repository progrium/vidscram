//! Render event contract: renderer → video, trace and report.
//!
//! The renderer emits one event whenever playback changes: a new attack, a
//! body cut or continuation decision, a fallback, a fade or a drop. Video
//! follows `actual_sample`, never `due_sample`.
//!
//! Timing: all sample fields are on the shared duplex engine clock.
//!   due_sample - observation_end   budget the scheduler granted
//!   ready_sample                   when the decision reached the renderer
//!   due_sample - ready_sample      slack (negative means late)
//!   actual_sample - due_sample     placement error (0 in simulation)
//! With the 384-sample offset only ~89 samples remain for detection,
//! search and handoff, so these are recorded exactly, never rounded to
//! blocks.

const t = @import("types.zig");

pub const Transition = enum(u8) {
    /// New attack starting at the stored source edge with a ≤0.5 ms ramp.
    attack = 0,
    /// Selection held; source cursor advances contiguously.
    @"continue" = 1,
    /// Jump to another position with a 2 ms crossfade.
    crossfade = 2,
    /// Fade to silence (gate close, source boundary, panic).
    fade_out = 3,
    /// Event was not played (stale or superseded). actual_sample = -1.
    dropped = 4,
};

pub const Fallback = enum(u8) {
    none = 0,
    /// Attack worker missed its deadline; preselected group attack played.
    attack_deadline = 1,
    /// Body worker missed its deadline; current audio continued or faded.
    body_deadline = 2,
    /// Search returned no candidate.
    no_candidate = 3,
    /// Result arrived for an event ID that was already superseded.
    stale_event = 4,
    /// Selection would have crossed a source boundary.
    source_boundary = 5,
    /// Operator panic.
    panic = 6,
};

pub const RenderEvent = extern struct {
    pub const jsonl_type = "render_event";

    /// Query (decision) this event realizes.
    event_id: t.EventId,
    /// Copied from the query: exclusive end of evidence used.
    observation_end: t.Sample,
    /// When the decision was handed to the renderer.
    ready_sample: t.Sample,
    /// Scheduled output sample (onset + schedule offset for attacks).
    due_sample: t.Sample,
    /// Output sample where the event actually took effect; -1 if dropped.
    actual_sample: t.Sample,
    source_id: t.SourceId,
    transition: Transition,
    fallback: Fallback,
    _pad: [2]u8 = .{ 0, 0 },
    /// Source sample that plays at actual_sample.
    source_cursor: t.Sample,
    /// Linear gain applied at actual_sample.
    gain: f32,
    _pad2: [4]u8 = @splat(0),

    pub fn slack(e: RenderEvent) t.Sample {
        return e.due_sample - e.ready_sample;
    }

    pub fn placementError(e: RenderEvent) ?t.Sample {
        return if (e.actual_sample < 0) null else e.actual_sample - e.due_sample;
    }
};
