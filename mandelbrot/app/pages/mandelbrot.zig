const std = @import("std");
const zx = @import("zx");
const web = zx.client.web;
const js = zx.client.js;

const optimize_level = @import("builtin").optimize;

/// Fractional escape: https://linas.org/art-gallery/escape/escape.html
fn escapeTime(x: f64, y: f64, iterations: usize) f64 {
    const C: std.math.Complex(f64) = .init(x, y);
    var old_Z: ?std.math.Complex(f64) = null;
    var Z = C;
    const iters = for (0..iterations) |iter| {
        Z = Z.mul(Z).add(C);
        if (Z.squaredMagnitude() >= 4.0) break iter;

        // Check for periodicity every 32nd iteration
        if (iter % 32 == 1) {
            if (old_Z != null and old_Z.?.im == Z.im and old_Z.?.re == Z.re) {
                return @floatFromInt(iterations); 
            }
            old_Z = Z;
        }
    } else return @floatFromInt(iterations);

    // Forced iterations to improve precision
    const i_float: f64 = @floatFromInt(iters + 2);
    Z = Z.mul(Z).add(C);
    Z = Z.mul(Z).add(C);

    // mu = m + frac = n + 1 - ln (ln |Z(n)|) / ln 2
    const ln_ln_mod = @log(@log(Z.magnitude()));
    return i_float - ln_ln_mod / std.math.ln2;
}

/// Asserts that between.@"0" < between.@"1"
fn scale(comptime T: type, val: usize, max_val: usize, between: struct{T, T}) T {
    std.debug.assert(between.@"0" < between.@"1");
    const norm = @as(T, @floatFromInt(val)) / @as(T, @floatFromInt(max_val));
    const res = norm * (between.@"1" - between.@"0") + between.@"0";
    return res;
}

const Pallete = [_]struct{u8, u8, u8} {
     .{66,  30,  15}, // brown 3
     .{25,   7,  26}, // dark violett
      .{9,   1,  47}, // darkest blue
      .{4,   4,  73}, // blue 5
      .{0,   7, 100}, // blue 4
     .{12,  44, 138}, // blue 3
     .{24,  82, 177}, // blue 2
     .{57, 125, 209}, // blue 1
    .{134, 181, 229}, // blue 0
    .{211, 236, 248}, // lightest blue
    .{241, 233, 191}, // lightest yellow
    .{248, 201,  95}, // light yellow
    .{255, 170,   0}, // dirty yellow
    .{204, 128,   0}, // brown 0
    .{153,  87,   0}, // brown 1
    .{106,  52,   3}, // brown 2
};

pub const Client = struct {
    var alloc: std.mem.Allocator = undefined;
    var component_io: std.Io = undefined;

    var canvas: ?web.HTMLCanvasElement = null;
    var ctx: ?web.CanvasRenderingContext2D = null;
    var img_buf: []u8 = &.{};

    var resize_cb: js.Callback = undefined;
    var wheel_cb: js.Callback = undefined;
    var draw_task: ?std.Io.Future(void) = null;

    const min_scaled_x: f64 = -2; 
    const max_scaled_x: f64 = 0.47;
    const min_scaled_y: f64 = -1.12; 
    const max_scaled_y: f64 = 1.12;

    var scaled_x_start = min_scaled_x; 
    var scaled_x_end = max_scaled_x;
    var scaled_y_start = min_scaled_y; 
    var scaled_y_end = max_scaled_y;

    // Register a max of 2 fingers pressed
    const PointerEventType = struct{id: i32, x: i32, y: i32};
    var pointer_events = [2]? PointerEventType{null, null};
    var original_pointer_pair: ?[2]PointerEventType = null;
    var original_boundary: ?struct{sx: f64, ex: f64, sy: f64, ey: f64} = null;
    var pointer_down_cb: js.Callback = undefined;
    var pointer_move_cb: js.Callback = undefined;
    var pointer_up_cb: js.Callback = undefined;

    pub fn attach(allocator: std.mem.Allocator, io: std.Io) void {
        alloc = allocator;
        component_io = io;
        if (canvas != null) return;
        _ = web.window().requestAnimationFrame(.fromFn(mount, .{.once = true}));
    }

    pub fn unmount() void {
        web.window().removeEventListener("resize", resize_cb, null);
        resize_cb.release();

        // Remove event listeners attached to canvas
        canvas.?.removeEventListener("pointerdown", pointer_down_cb, null);
        canvas.?.removeEventListener("pointermove", pointer_move_cb, null);
        canvas.?.removeEventListener("pointerup", pointer_up_cb, null);
        canvas.?.removeEventListener("pointercancel", pointer_up_cb, null);
        canvas.?.removeEventListener("pointerout", pointer_up_cb, null);
        canvas.?.removeEventListener("pointerleave", pointer_up_cb, null);
        pointer_down_cb.release();
        pointer_move_cb.release();
        pointer_up_cb.release();

        ctx.?.deinit();
        canvas.?.deinit();
        alloc.free(img_buf);
    }

    fn mount(_: []const js.Value) void {
        const doc = web.document();
        defer doc.deinit();

        canvas = blk: {
            const eles = doc.getElementsByTagName("canvas");
            break :blk eles.item(0).?.as(web.HTMLCanvasElement);
        };
        ctx = web.context2d(canvas.?);

        // Resize and first paint on init
        resize();
        draw();

        resize_cb = .fromFn(onResize, .{});
        web.window().addEventListener("resize", resize_cb, null);

        wheel_cb = .fromFn(onWheel, .{});
        canvas.?.addEventListener("wheel", wheel_cb, null);

        pointer_down_cb = .fromFn(onPointerDown, .{});
        canvas.?.addEventListener("pointerdown", pointer_down_cb, null);

        pointer_move_cb = .fromFn(onPointerMove, .{});
        canvas.?.addEventListener("pointermove", pointer_move_cb, null);

        pointer_up_cb = .fromFn(onPointerUp, .{});
        canvas.?.addEventListener("pointerup", pointer_up_cb, null);
        canvas.?.addEventListener("pointercancel", pointer_up_cb, null);
        canvas.?.addEventListener("pointerout", pointer_up_cb, null);
        canvas.?.addEventListener("pointerleave", pointer_up_cb, null);
    }

    fn onResize(_: []const js.Value) void {
        resize();
        draw();
    }

    /// Only modifies the dimensions, need to seperately call draw(). 
    /// zoom_factor being > 1 implies a zoom out and < 1 implies a zoom in.
    /// For a wheel - we want to zoom around center slightly shifted towards where
    /// cursor points at. For a pinch however it is better UX to directly center onto
    /// the mid point of where the user points at.
    fn zoom(ptr_x: i32, ptr_y: i32, target_h: i32, target_w: i32, zoom_factor: f64, 
        zoom_relative: bool) void {
        // Calculate the new x deltas and y deltas
        const dx, const dy = blk: {
            const max_dx = max_scaled_x - min_scaled_x;
            const max_dy = max_scaled_y - min_scaled_y;

            const delta_x = @min((scaled_x_end - scaled_x_start) * zoom_factor, max_dx);
            const delta_y = @min((scaled_y_end - scaled_y_start) * zoom_factor, max_dy);

            if (zoom_factor < 1 and (delta_x < 1e-14 or delta_y < 1e-14)) {
                if (optimize_level == .debug) 
                    std.log.info("Cannot zoom in further", .{});
                return;
            }

            if (zoom_factor > 1 and 
                @abs(scaled_x_start - min_scaled_x) < 1e-10 and 
                @abs(scaled_x_end - max_scaled_x) < 1e-10 and 
                @abs(scaled_y_start - min_scaled_y) < 1e-10 and 
                @abs(scaled_y_end - max_scaled_y) < 1e-10
            ) {
                if (optimize_level == .debug) 
                    std.log.info("Cannot zoom out further", .{});
                return; 
            }

            break :blk .{delta_x, delta_y};
        };

        // Center of the current target dimensions
        const cx = (scaled_x_end + scaled_x_start) / 2;
        const cy = (scaled_y_end + scaled_y_start) / 2;

        // Figure out where the mouse was pointing at (relative to translated coordinates)
        const mx = scale(f64, @intCast(ptr_x), @intCast(target_w), 
            .{scaled_x_start, scaled_x_end});
        const my = scale(f64, @intCast(ptr_y), @intCast(target_h), 
            .{scaled_y_start, scaled_y_end});

        // Directly centering to the mouse cursor makes the scroll jumpy
        const mx_damped = if (zoom_relative) cx - ((cx - mx) * 0.25) else mx;
        const my_damped = if (zoom_relative) cy - ((cy - my) * 0.25) else my;

        // As we zoom in/out we ensure that the start / end remains within consts defined.
        scaled_x_start = @min(@max(min_scaled_x, mx_damped - (dx / 2)), max_scaled_x - dx);
        scaled_y_start = @min(@max(min_scaled_y, my_damped - (dy / 2)), max_scaled_y - dy);
        scaled_x_end = scaled_x_start + dx;
        scaled_y_end = scaled_y_start + dy;

        if (optimize_level == .debug) 
            std.log.info("Updated boundary (ZOOM): X({}, {}), Y({}, {})", 
                .{scaled_x_start, scaled_x_end, scaled_y_start, scaled_y_end});
    }

    fn onWheel(args: []const js.Value) void {
        const evt: web.WheelEvent = .{ .h = args[0] };
        defer evt.deinit();

        evt.preventDefault();
        const target = evt.target().?.as(web.HTMLElement);
        defer target.deinit();

        const zoom_factor: f64 = if (evt.deltaY() < 0) 0.9 else 1.1;
        zoom(evt.clientX(), evt.clientY(), target.clientHeight(), 
            target.clientWidth(), zoom_factor, true);

        draw(); // Redraw the canvas
    }

    fn onPointerUp(args: []const js.Value) void { 
        const evt: web.PointerEvent = .{.h = args[0]};
        defer evt.deinit();

        const ptr_id = evt.pointerId();
        if (pointer_events[0] != null and pointer_events[0].?.id == ptr_id) {
            pointer_events[0] = null;
        } else if (pointer_events[1] != null and pointer_events[1].?.id == ptr_id) {
            pointer_events[1] = null;
        }

        // Only one pointer still on screen, pinch gesture not relevant anymore
        if (pointer_events[0] == null or pointer_events[1] == null) {
            original_pointer_pair = null;
            original_boundary = null;
        }

        if (optimize_level == .debug) {
            std.log.info("Tap out: {any}", .{pointer_events});
        }

        const cl = canvas.?.classList();
        defer cl.deinit();
        cl.remove(.{"pressed"});
    }

    fn calcPointerDiff(x1: i32, y1: i32, x2: i32, y2: i32) f32 {
        return std.math.hypot(
            @as(f32, @floatFromInt(x1 - x2)), 
            @as(f32, @floatFromInt(y1 - y2)), 
        );
    }

    fn onPointerDown(args: []const js.Value) void { 
        const evt: web.PointerEvent = .{ .h = args[0] };
        defer evt.deinit();

        if (pointer_events[0] != null and pointer_events[1] != null) {
            if (optimize_level == .debug)
                std.log.info("Ignoring pointer event (buffer full)", .{});
            return;
        }

        pointer_events[if (pointer_events[0] == null) 0 else 1] = 
            .{.id = evt.pointerId(), .x = evt.clientX(), .y = evt.clientY()};

        if (pointer_events[0] != null and pointer_events[1] != null) {
            original_pointer_pair = .{ pointer_events[0].?, pointer_events[1].? };
            original_boundary = .{.sx = scaled_x_start, .ex = scaled_x_end, 
                .sy = scaled_y_start, .ey = scaled_y_end};
        }

        if (optimize_level == .debug) {
            std.log.info("Tap on: {any}", .{pointer_events});
        }

        const cl = canvas.?.classList();
        defer cl.deinit();
        cl.add(.{"pressed"});
    }

    fn onPointerMove(args: []const js.Value) void {
        const evt: web.PointerEvent = .{ .h = args[0] };
        defer evt.deinit();

        // Nothing pressed yet, can ignore
        if (pointer_events[0] == null and pointer_events[1] == null) {
            return;
        }

        // Prevent it from bubbling to parent and 
        // disable default behaviour
        evt.preventDefault();
        evt.stopPropagation();

        const width = scaled_x_end - scaled_x_start;
        const height = scaled_y_end - scaled_y_start;

        // Both pointers pressed - handle ZOOM
        // MOZ docs: /docs/Web/API/Pointer_events/Pinch_zoom_gestures
        if (original_pointer_pair) |original_evt| {
            // Find the event on cache and update with curr 
            const idx: usize = if (pointer_events[0].?.id == evt.pointerId()) 0 else 1;
            pointer_events[idx] = .{.id = evt.pointerId(), .x = evt.clientX(), 
                .y = evt.clientY()};

            const prev_diff = calcPointerDiff(original_evt[0].x, original_evt[0].y, 
                original_evt[1].x, original_evt[1].y);

            const curr_diff = calcPointerDiff(
                pointer_events[0].?.x, pointer_events[0].?.y, 
                pointer_events[1].?.x, pointer_events[1].?.y,
            );

            if (@abs(curr_diff - prev_diff) > 1) {
                const mid_x = @divTrunc(original_evt[0].x + original_evt[1].x, 2);
                const mid_y = @divTrunc(original_evt[0].y + original_evt[1].y, 2);
                const zoom_factor: f64 = prev_diff / curr_diff;

                // Restore the original boundary before trying to zoom in
                scaled_x_start = original_boundary.?.sx;
                scaled_x_end = original_boundary.?.ex;
                scaled_y_start = original_boundary.?.sy;
                scaled_y_end = original_boundary.?.ey;

                zoom(mid_x, mid_y, canvas.?.clientHeight(), canvas.?.clientWidth(), 
                    zoom_factor, false);

                if (optimize_level == .debug) {
                    std.log.info("ZOOM {s} at ({}, {}) - {any}", .{
                        if (curr_diff > prev_diff) "IN" else "OUT", 
                        mid_x, mid_y, pointer_events
                    });
                }
            }
        }

        // Single pointer pressed - handle PAN
        else {
            const idx: usize = if (pointer_events[0] != null) 0 else 1;
            const prev_pos = pointer_events[idx].?;
            pointer_events[idx] = .{.id = evt.pointerId(), .x = evt.clientX(), 
                .y = evt.clientY()};

            const dx: f64 = @floatFromInt(evt.clientX() - prev_pos.x);
            const dy: f64 = @floatFromInt(evt.clientY() - prev_pos.y);

            const dx_scaled = dx / @as(f64, @floatFromInt(canvas.?.clientWidth())) * width;
            const dy_scaled = dy / @as(f64, @floatFromInt(canvas.?.clientHeight())) * height;

            scaled_x_start = @min(@max(scaled_x_start - dx_scaled, min_scaled_x), max_scaled_x - width);
            scaled_y_start = @min(@max(scaled_y_start - dy_scaled, min_scaled_y), max_scaled_y - height);

            scaled_x_end = scaled_x_start + width;
            scaled_y_end = scaled_y_start + height;

            if (optimize_level == .debug) {
                std.log.info("Updated boundary (PAN): X({}, {}), Y({}, {})", 
                    .{scaled_x_start, scaled_x_end, scaled_y_start, scaled_y_end});
            }
        } 

        draw(); // redraw the canvas
    }

    /// Only modifies the dimensions, must can draw seperately
    fn resize() void {
        const height: u32 = @intCast(web.window().innerHeight());
        const width: u32 = @intCast(web.window().innerWidth());
        canvas.?.setHeight(height);
        canvas.?.setWidth(width);
        img_buf = alloc.realloc(img_buf, 4 * height * width) catch @panic("OOM");
        if (optimize_level == .debug) {
            std.log.info("Canvas resized: {}, {}", .{height, width});
        }
    }

    fn cancelDraw() void {
        if (draw_task) |*task| task.cancel(component_io);
        draw_task = null;
    }

    fn lerp(c1: struct{u8, u8, u8}, c2: struct{u8, u8, u8}, t: f64) struct {u8, u8, u8} {
        const r1, const g1, const b1 = c1;
        const r2, const g2, const b2 = c2;

        const rf1 = @as(f64, @floatFromInt(r1));
        const gf1 = @as(f64, @floatFromInt(g1));
        const bf1 = @as(f64, @floatFromInt(b1));

        const rf2 = @as(f64, @floatFromInt(r2));
        const gf2 = @as(f64, @floatFromInt(g2));
        const bf2 = @as(f64, @floatFromInt(b2));

        return .{
            @intFromFloat(std.math.lerp(rf1, rf2, t)),
            @intFromFloat(std.math.lerp(gf1, gf2, t)),
            @intFromFloat(std.math.lerp(bf1, bf2, t)),
        };
    }

    fn draw() void {
        cancelDraw(); // Cancel pending draws before proceeding

        const C = struct {
            w: usize, h: usize, max_iters: usize = 1000,

            pub fn run(self: @This()) void {
                // Debounce
                component_io.sleep(.fromMilliseconds(250), .awake) catch {
                    if (optimize_level == .debug)
                        std.log.info("Draw cancelled pre draw", .{});
                    return;
                };

                // Double check if we can proceed with filling
                std.debug.assert(self.h * self.w * 4 == img_buf.len);

                // Performance check
                const before = std.Io.Clock.Timestamp.now(component_io, .awake);

                // Draw contents to the buf
                for (0..self.h) |y| {
                    // Cancellation check
                    component_io.checkCancel() catch {
                        if (optimize_level == .debug)
                            std.log.info("Draw cancelled mid draw", .{});
                        return;
                    };

                    // Y in terms of the boundaries we are zoomed in at
                    const scaled_y = scale(f64, y, self.h, .{scaled_y_start, 
                        scaled_y_end});

                    for (0..self.w) |x| {
                        const scaled_x = scale(f64, x, self.w, .{scaled_x_start, 
                            scaled_x_end});

                        const color = blk: {
                            const mu = escapeTime(scaled_x, scaled_y, self.max_iters);
                            const max_i_f: f64 = @floatFromInt(self.max_iters);
                            const mu_clamped = std.math.clamp(mu, 0, max_i_f);
                            const idx: usize = @intFromFloat(mu_clamped);

                            const c1 = if (idx == 0 or idx == self.max_iters) 
                                .{0, 0, 0} else Pallete[idx % Pallete.len];
                            const c2 = if (idx + 1 == self.max_iters) 
                                .{0, 0, 0} else Pallete[(idx + 1) % Pallete.len];

                            const t = mu_clamped - @trunc(mu_clamped);
                            break :blk lerp(c1, c2, t);
                        };

                        const i = (y * self.w * 4) + (x * 4);
                        img_buf[i], img_buf[i+1], img_buf[i+2], img_buf[i+3] = 
                            .{color.@"0", color.@"1", color.@"2", 255};
                    }
                }

                // Paint onto canvas
                const img = web.ImageData.new4(img_buf, self.w, self.h, null);
                defer img.deinit();
                ctx.?.putImageData(img, 0, 0);

                // Log the time taken
                if (optimize_level == .debug) {
                    const after = std.Io.Clock.Timestamp.untilNow(before, component_io);
                    const elapsed = after.raw.toSeconds();
                    std.log.info("Compute finished in {} seconds", .{elapsed});
                }
            }
        };

        const runner = C{.h = canvas.?.height(), .w = canvas.?.width()};
        draw_task = std.Io.async(component_io, C.run, .{runner});
    }
};
