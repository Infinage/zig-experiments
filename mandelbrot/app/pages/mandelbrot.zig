const std = @import("std");
const zx = @import("zx");
const web = zx.client.web;
const js = zx.client.js;

const optimize_level = @import("builtin").optimize;

fn check(x: f64, y: f64, iterations: usize) usize {
    {
        // Main cardioid test
        const t = x - 0.25;
        const q = (t * t) + (y * y);
        if (q * (q + x) < 0.25 * y * y) return iterations;
    }

    {
        // Period-2 bulb test
        if ((x + 1.0) * (x + 1.0) + y * y < 0.0625)
            return iterations;
    }

    {
        // Regular
        const C: std.math.Complex(f64) = .init(x, y);
        var Z = C;
        return for (0..iterations) |iter| {
            if (Z.squaredMagnitude() >= 4.0) break iter;
            Z = Z.mul(Z).add(C);
        } else iterations;
    }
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
    var pointer_events = [2]?struct{id: i32, x: i32, y: i32} {null, null};
    var pointer_down_cb: js.Callback = undefined;
    var pointer_move_cb: js.Callback = undefined;
    var pointer_up_cb: js.Callback = undefined;
    var pointer_prev_diff: ?f32 = null;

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

    /// Only modifies the dimensions, need to seperately call draw()
    fn zoom(ptr_x: i32, ptr_y: i32, target_h: i32, target_w: i32, zoom_in: bool) void {
        // Center of the current target dimensions
        const cx = (scaled_x_end + scaled_x_start) / 2;
        const cy = (scaled_y_end + scaled_y_start) / 2;

        // Figure out where the mouse was pointing at (relative to translated coordinates)
        const mx = scale(f64, @intCast(ptr_x), @intCast(target_w), 
            .{scaled_x_start, scaled_x_end});
        const my = scale(f64, @intCast(ptr_y), @intCast(target_h), 
            .{scaled_y_start, scaled_y_end});

        // Directly centering to the mouse cursor makes the scroll jumpy
        const mx_nerfed = cx - ((cx - mx) * 0.25);
        const my_nerfed = cy - ((cy - my) * 0.25);

        // Calculate the new x deltas and y deltas - we will use 
        // this to determine the start / end positions.
        const factor: f64 = if (zoom_in) 0.9 else 1.1;
        const dy = @min((scaled_y_end - scaled_y_start) * factor, 
            max_scaled_y - min_scaled_y); // Don't zoom out beyond consts
        const dx = @min((scaled_x_end - scaled_x_start) * factor, 
            max_scaled_x - min_scaled_x); // Don't zoom out beyond consts

        // Prevent zoom in beyond a level
        if ((dy < 1e-14 or dx < 1e-14) and factor < 1) return;

        // As we zoom in/out we ensure that the start / end remains within consts defined.
        scaled_x_start = @min(@max(min_scaled_x, mx_nerfed - (dx / 2)), max_scaled_x - dx);
        scaled_y_start = @min(@max(min_scaled_y, my_nerfed - (dy / 2)), max_scaled_y - dy);
        scaled_x_end = scaled_x_start + dx;
        scaled_y_end = scaled_y_start + dy;
    }

    fn onWheel(args: []const js.Value) void {
        const evt: web.WheelEvent = .{ .h = args[0] };
        defer evt.deinit();

        evt.preventDefault();
        const target = evt.target().?.as(web.HTMLElement);
        defer target.deinit();

        zoom(evt.clientX(), evt.clientY(), target.clientHeight(), 
            target.clientWidth(), evt.deltaY() < 0);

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
            const ptr1 = pointer_events[0].?;
            const ptr2 = pointer_events[1].?;
            pointer_prev_diff = calcPointerDiff(ptr1.x, ptr1.y, ptr2.x, ptr2.y);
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

        const target = evt.target().?.as(web.HTMLElement);
        defer target.deinit();

        const width = scaled_x_end - scaled_x_start;
        const height = scaled_y_end - scaled_y_start;

        // Both pointers pressed - handle ZOOM
        // MOZ docs: /docs/Web/API/Pointer_events/Pinch_zoom_gestures
        if (pointer_events[0] != null and pointer_events[1] != null) {
            // Find the event on cache and update with curr 
            const idx: usize = if (pointer_events[0].?.id == evt.pointerId()) 0 else 1;
            pointer_events[idx] = .{.id = evt.pointerId(), .x = evt.clientX(), 
                .y = evt.clientY()};

            const curr_diff = blk: {
                const ptr1 = pointer_events[0].?;
                const ptr2 = pointer_events[1].?;
                break :blk calcPointerDiff(ptr1.x, ptr1.y, ptr2.x, ptr2.y);
            };

            const mid_x = @divTrunc(pointer_events[0].?.x + pointer_events[1].?.x, 2);
            const mid_y = @divTrunc(pointer_events[0].?.y + pointer_events[1].?.y, 2);
            if (@abs(curr_diff - pointer_prev_diff.?) > 1) {
                zoom(mid_x, mid_y, target.clientHeight(), target.clientWidth(), 
                    curr_diff > pointer_prev_diff.?);

                if (optimize_level == .debug) {
                    std.log.info("ZOOM {s} [{?}, {}] at ({}, {}) - {any}", .{
                        if (curr_diff > pointer_prev_diff.?) "IN" else "OUT", 
                        pointer_prev_diff, curr_diff, mid_x, mid_y, pointer_events
                    });
                }
            }

            pointer_prev_diff = curr_diff;
        }

        // Single pointer pressed - handle PAN
        else {
            const prev_pos = pointer_events[0] orelse pointer_events[1].?;
            const dx: f64 = @floatFromInt(evt.clientX() - prev_pos.x);
            const dy: f64 = @floatFromInt(evt.clientY() - prev_pos.y);

            const dx_scaled = dx / @as(f64, @floatFromInt(target.clientWidth())) * width;
            const dy_scaled = dy / @as(f64, @floatFromInt(target.clientHeight())) * height;

            scaled_x_start = @min(@max(scaled_x_start - dx_scaled, min_scaled_x), max_scaled_x - width);
            scaled_x_end = scaled_x_start + width;
            scaled_y_start = @min(@max(scaled_y_start - dy_scaled, min_scaled_y), max_scaled_y - height);
            scaled_y_end = scaled_y_start + height;

            if (optimize_level == .debug) {
                std.log.info("Updated boundary: X({}, {}), Y({}, {})", 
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

    fn draw() void {
        cancelDraw(); // Cancel pending draws before proceeding

        const C = struct {
            w: usize, h: usize, maxIters: usize = 500,

            pub fn run(self: @This()) void {
                // Double check if we can proceed with filling
                std.debug.assert(self.h * self.w * 4 == img_buf.len);

                // Performance check
                const before = std.Io.Clock.Timestamp.now(component_io, .awake);

                // Draw contents to the buf
                for (0..self.h) |y| {
                    // Cancellation check
                    std.Io.checkCancel(component_io) catch return;

                    for (0..self.w) |x| {
                        const scaled_x = scale(f64, x, self.w, .{scaled_x_start, scaled_x_end});
                        const scaled_y = scale(f64, y, self.h, .{scaled_y_start, scaled_y_end});
                        const iters = check(scaled_x, scaled_y, self.maxIters);
                        const c = Pallete[iters % Pallete.len];
                        const i = (y * self.w * 4) + (x * 4);
                        img_buf[i], img_buf[i+1], img_buf[i+2], img_buf[i+3] = 
                            if (iters <= 0 or iters >= self.maxIters) .{0, 0, 0, 255}
                            else .{c.@"0", c.@"1", c.@"2", 255};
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
