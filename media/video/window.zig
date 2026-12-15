//! Live video window on macOS: an AppKit window whose layer shows one
//! proxy frame per display refresh. AppKit, QuartzCore and CoreGraphics
//! are opened with dlopen and driven through the Objective-C runtime, so
//! the binary cross-compiles without an SDK. Must run on the main thread.
//!
//! Close the window or press Escape to end a live run.

const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .macos;

pub const Error = error{ Unsupported, FrameworkMissing, WindowFailed };

const Id = ?*anyopaque;
const Sel = ?*anyopaque;

const NSRect = extern struct { x: f64, y: f64, w: f64, h: f64 };

const Rt = struct {
    getClass: *const fn ([*:0]const u8) callconv(.c) Id,
    registerName: *const fn ([*:0]const u8) callconv(.c) Sel,
    msgSend: *const anyopaque,
    poolPush: *const fn () callconv(.c) ?*anyopaque,
    poolPop: *const fn (?*anyopaque) callconv(.c) void,
    colorSpaceRGB: *const fn () callconv(.c) ?*anyopaque,
    colorSpaceRelease: *const fn (?*anyopaque) callconv(.c) void,
    bitmapCreate: *const fn (?*anyopaque, usize, usize, usize, usize, ?*anyopaque, u32) callconv(.c) ?*anyopaque,
    bitmapImage: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    imageRelease: *const fn (?*anyopaque) callconv(.c) void,
    contextRelease: *const fn (?*anyopaque) callconv(.c) void,
};

var rt: Rt = undefined;
var loaded = false;

fn load() Error!void {
    if (!supported) return error.Unsupported;
    if (loaded) return;
    var objc = std.DynLib.openZ("/usr/lib/libobjc.A.dylib") catch return error.FrameworkMissing;
    // Loading AppKit registers its classes (and Foundation's, QuartzCore's).
    _ = std.DynLib.openZ("/System/Library/Frameworks/AppKit.framework/AppKit") catch return error.FrameworkMissing;
    _ = std.DynLib.openZ("/System/Library/Frameworks/QuartzCore.framework/QuartzCore") catch return error.FrameworkMissing;
    var cg = std.DynLib.openZ("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics") catch return error.FrameworkMissing;
    rt = .{
        .getClass = objc.lookup(@FieldType(Rt, "getClass"), "objc_getClass") orelse return error.FrameworkMissing,
        .registerName = objc.lookup(@FieldType(Rt, "registerName"), "sel_registerName") orelse return error.FrameworkMissing,
        .msgSend = objc.lookup(*const anyopaque, "objc_msgSend") orelse return error.FrameworkMissing,
        .poolPush = objc.lookup(@FieldType(Rt, "poolPush"), "objc_autoreleasePoolPush") orelse return error.FrameworkMissing,
        .poolPop = objc.lookup(@FieldType(Rt, "poolPop"), "objc_autoreleasePoolPop") orelse return error.FrameworkMissing,
        .colorSpaceRGB = cg.lookup(@FieldType(Rt, "colorSpaceRGB"), "CGColorSpaceCreateDeviceRGB") orelse return error.FrameworkMissing,
        .colorSpaceRelease = cg.lookup(@FieldType(Rt, "colorSpaceRelease"), "CGColorSpaceRelease") orelse return error.FrameworkMissing,
        .bitmapCreate = cg.lookup(@FieldType(Rt, "bitmapCreate"), "CGBitmapContextCreate") orelse return error.FrameworkMissing,
        .bitmapImage = cg.lookup(@FieldType(Rt, "bitmapImage"), "CGBitmapContextCreateImage") orelse return error.FrameworkMissing,
        .imageRelease = cg.lookup(@FieldType(Rt, "imageRelease"), "CGImageRelease") orelse return error.FrameworkMissing,
        .contextRelease = cg.lookup(@FieldType(Rt, "contextRelease"), "CGContextRelease") orelse return error.FrameworkMissing,
    };
    loaded = true;
}

fn class(name: [*:0]const u8) Id {
    return rt.getClass(name);
}

/// objc_msgSend cast to the exact signature `F` (arm64 has no variadic
/// shortcut: every call site needs its real prototype).
fn send(comptime Ret: type, obj: Id, name: [*:0]const u8, args: anytype) Ret {
    const Args = @TypeOf(args);
    const ts = @typeInfo(Args).@"struct".field_types;
    const F = switch (ts.len) {
        0 => fn (Id, Sel) callconv(.c) Ret,
        1 => fn (Id, Sel, ts[0]) callconv(.c) Ret,
        2 => fn (Id, Sel, ts[0], ts[1]) callconv(.c) Ret,
        3 => fn (Id, Sel, ts[0], ts[1], ts[2]) callconv(.c) Ret,
        4 => fn (Id, Sel, ts[0], ts[1], ts[2], ts[3]) callconv(.c) Ret,
        else => @compileError("too many arguments"),
    };
    const f: *const F = @ptrCast(@alignCast(rt.msgSend));
    return @call(.auto, f, .{ obj, rt.registerName(name) } ++ args);
}

fn nsString(s: [*:0]const u8) Id {
    return send(Id, class("NSString"), "stringWithUTF8String:", .{s});
}

pub const Window = struct {
    app: Id,
    window: Id,
    layer: Id,
    colorspace: ?*anyopaque,
    width: usize,
    height: usize,
    rgbx: []u8,
    gpa: std.mem.Allocator,
    closed: bool = false,

    /// Open a window sized for `width` × `height` frames.
    pub fn open(gpa: std.mem.Allocator, title: [*:0]const u8, width: usize, height: usize) Error!Window {
        try load();
        const pool = rt.poolPush();
        defer rt.poolPop(pool);
        const app = send(Id, class("NSApplication"), "sharedApplication", .{});
        if (app == null) return error.WindowFailed;
        _ = send(u8, app, "setActivationPolicy:", .{@as(i64, 0)}); // regular: Dock icon, focus
        const scale: f64 = if (width < 960) 2 else 1;
        const rect: NSRect = .{ .x = 120, .y = 120, .w = @as(f64, @floatFromInt(width)) * scale, .h = @as(f64, @floatFromInt(height)) * scale };
        const style: u64 = 1 | 2 | 4 | 8; // titled, closable, miniaturizable, resizable
        const win = send(Id, send(Id, class("NSWindow"), "alloc", .{}), "initWithContentRect:styleMask:backing:defer:", .{ rect, style, @as(u64, 2), @as(u8, 0) });
        if (win == null) return error.WindowFailed;
        send(void, win, "setReleasedWhenClosed:", .{@as(u8, 0)});
        send(void, win, "setTitle:", .{nsString(title)});
        send(void, win, "setBackgroundColor:", .{send(Id, class("NSColor"), "blackColor", .{})});
        const view = send(Id, win, "contentView", .{});
        send(void, view, "setWantsLayer:", .{@as(u8, 1)});
        const layer = send(Id, view, "layer", .{});
        if (layer == null) return error.WindowFailed;
        send(void, layer, "setContentsGravity:", .{nsString("resizeAspect")});
        send(void, layer, "setBackgroundColor:", .{send(?*anyopaque, send(Id, class("NSColor"), "blackColor", .{}), "CGColor", .{})});
        send(void, win, "center", .{});
        send(void, win, "makeKeyAndOrderFront:", .{@as(Id, null)});
        send(void, app, "finishLaunching", .{});
        send(void, app, "activateIgnoringOtherApps:", .{@as(u8, 1)});
        const rgbx = gpa.alloc(u8, width * height * 4) catch return error.WindowFailed;
        return .{ .app = app, .window = win, .layer = layer, .colorspace = rt.colorSpaceRGB(), .width = width, .height = height, .rgbx = rgbx, .gpa = gpa };
    }

    pub fn close(w: *Window) void {
        const pool = rt.poolPush();
        defer rt.poolPop(pool);
        if (!w.closed) send(void, w.window, "close", .{});
        w.closed = true;
        rt.colorSpaceRelease(w.colorspace);
        w.gpa.free(w.rgbx);
        // Drain the close so the window disappears before the report.
        _ = w.pump();
    }

    /// Handle pending window events. False once the window was closed or
    /// Escape was pressed.
    pub fn pump(w: *Window) bool {
        const pool = rt.poolPush();
        defer rt.poolPop(pool);
        const mode = nsString("kCFRunLoopDefaultMode");
        const past = send(Id, class("NSDate"), "distantPast", .{});
        while (true) {
            const ev = send(Id, w.app, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(u64, std.math.maxInt(u64)), past, mode, @as(u8, 1) });
            if (ev == null) break;
            const ty = send(u64, ev, "type", .{});
            if (ty == 10 and send(u16, ev, "keyCode", .{}) == 53) { // key down, Escape
                w.closed = true;
                continue;
            }
            if (ty == 10 or ty == 11) continue; // other keys: no responder, no beep
            send(void, w.app, "sendEvent:", .{ev});
        }
        send(void, w.app, "updateWindows", .{});
        if (!w.closed and send(u8, w.window, "isVisible", .{}) == 0 and send(u8, w.window, "isMiniaturized", .{}) == 0) w.closed = true;
        return !w.closed;
    }

    /// Show an rgb24 frame of the window's size; null shows black.
    pub fn show(w: *Window, rgb: ?[]const u8) void {
        if (w.closed) return;
        const pool = rt.poolPush();
        defer rt.poolPop(pool);
        if (rgb) |px| {
            const n = w.width * w.height;
            for (0..n) |i| {
                w.rgbx[i * 4 + 0] = px[i * 3 + 0];
                w.rgbx[i * 4 + 1] = px[i * 3 + 1];
                w.rgbx[i * 4 + 2] = px[i * 3 + 2];
                w.rgbx[i * 4 + 3] = 255;
            }
        } else @memset(w.rgbx, 0);
        // kCGImageAlphaNoneSkipLast: bytes are R, G, B, unused.
        const ctx = rt.bitmapCreate(w.rgbx.ptr, w.width, w.height, 8, w.width * 4, w.colorspace, 5);
        if (ctx == null) return;
        defer rt.contextRelease(ctx);
        const img = rt.bitmapImage(ctx);
        if (img == null) return;
        defer rt.imageRelease(img);
        const tx = class("CATransaction");
        send(void, tx, "begin", .{});
        send(void, tx, "setDisableActions:", .{@as(u8, 1)});
        send(void, w.layer, "setContents:", .{img});
        send(void, tx, "commit", .{});
    }
};
