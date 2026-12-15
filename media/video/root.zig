//! Media lane (D): proxy frames and the trace-driven video player.
//!
//!   jpeg.zig      baseline JPEG decoder (no allocation per frame)
//!   pack.zig      frames.pack formats, sizes and table checks
//!   barcode.zig   frame identity barcodes in numbered test footage
//!   timeline.zig  render events → what is audible at each output sample
//!   player.zig    per-refresh frame choice with a simulated decoder
//!   preview.zig   renderPreview: player → frames, identity check, MP4
//!
//! Video follows RenderEvent.actual_sample, never due_sample. Import
//! shared types from `contracts` only.

const std = @import("std");
pub const contracts = @import("contracts");
pub const jpeg = @import("jpeg.zig");
pub const pack = @import("pack.zig");
pub const barcode = @import("barcode.zig");
pub const timeline = @import("timeline.zig");
pub const player = @import("player.zig");
pub const preview = @import("preview.zig");

pub const renderPreview = preview.renderPreview;
pub const PreviewOptions = preview.PreviewOptions;
pub const PreviewStats = preview.PreviewStats;
pub const RefreshRecord = preview.RefreshRecord;

test {
    std.testing.refAllDecls(@This());
}
