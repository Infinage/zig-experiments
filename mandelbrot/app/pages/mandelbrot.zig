const std = @import("std");
const zx = @import("zx");
const web = zx.client.web;
const js = zx.client.js;

const optimize_level = @import("builtin").optimize;

/// Fractional escape: https://linas.org/art-gallery/escape/escape.html
fn escapeTime(x: f64, y: f64, iterations: usize) f64 {
    {
        // --- Early exit tests for first paint ---
        // Main cardioid
        const t = x - 0.25;
        const q = (t * t) + (y * y);
        if (q * (q + t) < 0.25 * y * y)
            return iterations;

        // Period-2 bulb
        const C: std.math.Complex(f64) = .init(x, y);
        if (C.add(.{.re = 1, .im = 0}).squaredMagnitude() < 0.0625)
            return iterations;
    }

    const C: std.math.Complex(f64) = .init(x, y);
    var old_Z: ?std.math.Complex(f64) = null;
    var Z = C;
    const iters = for (0..iterations) |iter| {
        Z = Z.mul(Z).add(C);
        if (Z.squaredMagnitude() >= 4.0) break iter;

        // Check for periodicity every 32nd iteration
        if (iter % 32 == 1) {
            if (old_Z != null and std.meta.eql(old_Z.?, Z)) {
                return iterations; 
            }
            old_Z = Z;
        }
    } else return iterations;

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

    pub const BoundaryType = struct { x_start: f64, x_end: f64, y_start: f64, y_end: f64, };
    pub const Bounds: BoundaryType = .{ .x_start = -2, .x_end = 0.47, .y_start = -1.12, .y_end = 1.12 };
    var boundary: BoundaryType = Bounds;
    var paint_cache: ?struct{b: BoundaryType, h: u32, w: u32, buf: []const u8} = null;

    // Register a max of 2 fingers pressed
    const PointerEventType = struct{id: i32, x: i32, y: i32};
    var pointer_events = [2]? PointerEventType{null, null};
    var original_pointer_pair: ?[2]PointerEventType = null;
    var original_boundary: ?BoundaryType = null;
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
        if (paint_cache) |c| alloc.free(c.buf);
    }

    fn mount(_: []const js.Value) void {
        const doc = web.document();
        defer doc.deinit();

        canvas = blk: {
            const eles = doc.getElementsByTagName("canvas");
            break :blk eles.item(0).?.as(web.HTMLCanvasElement);
        };
        ctx = web.context2d(canvas.?);

        // try reading from url hash and set location if found
        const requested_boundary = blk: {
            const hash = web.window().location().hash(alloc) catch "";
            defer alloc.free(hash);

            var req = std.mem.zeroes(BoundaryType);
            var iter = std.mem.splitScalar(u8, hash[1..], ',');

            while (iter.next()) |pair| {
                const key, const val = std.mem.cutScalar(u8, pair, '=') orelse break;
                const valf = std.fmt.parseFloat(f64, val) catch break;
                if (std.mem.eql(u8, key, "xs")) {
                    if (req.x_start != 0) break;
                    req.x_start = valf;
                } else if (std.mem.eql(u8, key, "xe")) {
                    if (req.x_end != 0) break;
                    req.x_end = valf;
                } else if (std.mem.eql(u8, key, "ys")) {
                    if (req.y_start != 0) break;
                    req.y_start = valf;
                } else if (std.mem.eql(u8, key, "ye")) {
                    if (req.y_end != 0) break;
                    req.y_end = valf;
                }
            } 

            // Bounds check
            else inline for (@typeInfo(BoundaryType).@"struct".field_names) |fname| {
                const valf = @field(req, fname);
                const boundf = @field(Bounds, fname);
                const cmp = std.math.order(valf, boundf);
                const within_max_bounds = cmp == .eq or cmp == (
                    if (comptime std.mem.endsWith(u8, fname, "_start")) .gt
                    else .lt
                );
                if (valf == 0 or !within_max_bounds) break;
            }

            // Ensure we don't have very tiny range
            else if (@abs(req.x_end - req.x_start) > 1e-14 
                and @abs(req.y_end - req.y_start) > 1e-14) break :blk req;

            // Return null on while loop breaking
            break :blk null;
        };

        // If boundary is set from url use it
        if (requested_boundary) |b| boundary = b;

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
            const max_dx = Bounds.x_end - Bounds.x_start;
            const max_dy = Bounds.y_end - Bounds.y_start;

            const delta_x = @min((boundary.x_end - boundary.x_start) * zoom_factor, max_dx);
            const delta_y = @min((boundary.y_end - boundary.y_start) * zoom_factor, max_dy);

            if (zoom_factor < 1 and (delta_x < 1e-14 or delta_y < 1e-14)) {
                if (optimize_level == .debug) 
                    std.log.info("Cannot zoom in further", .{});
                return;
            }

            if (zoom_factor > 1 and 
                @abs(boundary.x_start - Bounds.x_start) < 1e-10 and 
                @abs(boundary.x_end - Bounds.x_end) < 1e-10 and 
                @abs(boundary.y_start - Bounds.y_start) < 1e-10 and 
                @abs(boundary.y_end - Bounds.y_end) < 1e-10
            ) {
                if (optimize_level == .debug) 
                    std.log.info("Cannot zoom out further", .{});
                return; 
            }

            break :blk .{delta_x, delta_y};
        };

        // Center of the current target dimensions
        const cx = (boundary.x_end + boundary.x_start) / 2;
        const cy = (boundary.y_end + boundary.y_start) / 2;

        // Figure out where the mouse was pointing at (relative to translated coordinates)
        const mx = scale(f64, @intCast(ptr_x), @intCast(target_w), 
            .{boundary.x_start, boundary.x_end});
        const my = scale(f64, @intCast(ptr_y), @intCast(target_h), 
            .{boundary.y_start, boundary.y_end});

        // Directly centering to the mouse cursor makes the scroll jumpy
        const mx_damped = if (zoom_relative) cx - ((cx - mx) * 0.25) else mx;
        const my_damped = if (zoom_relative) cy - ((cy - my) * 0.25) else my;

        // As we zoom in/out we ensure that the start / end remains within consts defined.
        boundary.x_start = @min(@max(Bounds.x_start, mx_damped - (dx / 2)), Bounds.x_end - dx);
        boundary.y_start = @min(@max(Bounds.y_start, my_damped - (dy / 2)), Bounds.y_end - dy);
        boundary.x_end = boundary.x_start + dx;
        boundary.y_end = boundary.y_start + dy;

        if (optimize_level == .debug) 
            std.log.info("Updated boundary (ZOOM): X({}, {}), Y({}, {})", 
                .{boundary.x_start, boundary.x_end, boundary.y_start, boundary.y_end});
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
            original_boundary = boundary;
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

        const width = boundary.x_end - boundary.x_start;
        const height = boundary.y_end - boundary.y_start;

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
                boundary = original_boundary.?;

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

            boundary.x_start = @min(@max(boundary.x_start - dx_scaled, Bounds.x_start), Bounds.x_end - width);
            boundary.y_start = @min(@max(boundary.y_start - dy_scaled, Bounds.y_start), Bounds.y_end - height);

            boundary.x_end = boundary.x_start + width;
            boundary.y_end = boundary.y_start + height;

            if (optimize_level == .debug) {
                std.log.info("Updated boundary (PAN): X({}, {}), Y({}, {})", 
                    .{boundary.x_start, boundary.x_end, boundary.y_start, boundary.y_end});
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
        paint_cache = null; // canvas is cleared and must be redrawn
        if (optimize_level == .debug) {
            std.log.info("Canvas resized: {}, {}", .{height, width});
        }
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
            @trunc(std.math.lerp(rf1, rf2, t)),
            @trunc(std.math.lerp(gf1, gf2, t)),
            @trunc(std.math.lerp(bf1, bf2, t)),
        };
    }

    /// Given scaled x and y (wrt. absolute imag plane), checks if the 
    /// coord is availble already from the snapshot. If yes retreives 
    /// the color from the imgBuffer.
    fn checkPaintCache(sx: f64, sy: f64) ?struct{u8, u8, u8} {
        if (paint_cache == null) return null;

        const cache = paint_cache.?;
        const dx = (cache.b.x_end - cache.b.x_start) / @as(f64, @floatFromInt(cache.w));
        const dy = (cache.b.y_end - cache.b.y_start) / @as(f64, @floatFromInt(cache.h));

        // Not inside prev snapshot
        if (sx < cache.b.x_start or sx > cache.b.x_end or 
            sy < cache.b.y_start or sy > cache.b.y_end) return null;

        const idx = blk: {
            // Relative from the previous boundary
            const x_rel = (sx - cache.b.x_start) / dx;
            const y_rel = (sy - cache.b.y_start) / dy;

            const x_rel_round = @round(x_rel);
            const y_rel_round = @round(y_rel);

            // Check that the rel offsets be as close to an integer as possible
            if (@abs(x_rel - x_rel_round) > 0.01 or
                @abs(y_rel - y_rel_round) > 0.01) return null;

            const x: usize = @intFromFloat(x_rel_round);
            const y: usize = @intFromFloat(y_rel_round);
            if (x >= cache.w or y >= cache.h) return null;

            break :blk (y * cache.w * 4) + (x * 4);
        };

        return .{cache.buf[idx], cache.buf[idx+1], cache.buf[idx+2]};
    }

    /// Blocks until the running task completes and unsets itself.
    /// If there was another cancelDraw our sleep would be interuptted
    /// at which point we know there is a new draw request, we can drop 
    /// the current one and let the new one handle things.
    fn cancelDraw() !void {
        while (draw_task) |*task| {
            task.cancel(component_io);
            try component_io.sleep(.fromMicroseconds(10), .real);
        }
    }

    fn draw() void {
         // Cancel pending draws before proceeding
        cancelDraw() catch return;

        // On success lets update the url params with dimensions
        const hash = alloc.print("xs={},xe={},ys={},ye={}", .{boundary.x_start, 
            boundary.x_end, boundary.y_start, boundary.y_end}) catch "";
        defer alloc.free(hash);
        web.window().location().setHash(hash);

        const C = struct {
            w: usize, h: usize, max_iters: usize = 10000,

            pub fn run(self: @This()) void {
                defer draw_task = null; // remove its own reference as done

                // Double check if we can proceed with filling
                std.debug.assert(self.h * self.w * 4 == img_buf.len);

                // iter_stat is used to deterime how frequently we 
                // should do the cancellation check.
                var iter_stat: struct {tot: f64, count: usize} = .{.tot = 0, .count = 0};

                // Progressive enhancement
                inline for ([_]usize {16, 8, 4, 2, 1}, 1..) |stride, phase| {
                    if (stride % 2 != 0 and stride != 1 and phase > 0) {
                        @compileError("Stride MUST be a multiple of 2; phase MUST be > 0");
                    }

                    // Performance timer & statistics. 
                    var from_cache: usize = 0;
                    const before = std.Io.Clock.Timestamp.now(component_io, .awake);

                    var y: usize = 0;
                    while (y < self.h): (y += stride) {
                        // Y in terms of the boundaries we are zoomed in at
                        const scaled_y = scale(f64, y, self.h, .{boundary.y_start, 
                            boundary.y_end});

                        var x: usize = 0;
                        while (x < self.w): (x += stride) {
                            const scaled_x = scale(f64, x, self.w, .{boundary.x_start, 
                                boundary.x_end});

                            const color = blk: {
                                const prev_stride = stride * 2;
                                if (phase > 1 and x % prev_stride == 0 and 
                                    y % prev_stride == 0) {
                                    const idx = (y * self.w * 4) + (x * 4);
                                    break :blk .{img_buf[idx], img_buf[idx+1], 
                                        img_buf[idx+2]};
                                }

                                if (checkPaintCache(scaled_x, scaled_y)) |c| {
                                    from_cache += 1;
                                    break :blk c;
                                }

                                const mu = escapeTime(scaled_x, scaled_y, self.max_iters);
                                if (phase == 1) {
                                    iter_stat.tot += mu; 
                                    iter_stat.count += 1;
                                }
                                
                                const max_i_f: f64 = @floatFromInt(self.max_iters);
                                const mu_clamped = std.math.clamp(mu, 0, max_i_f);
                                const idx: usize = @trunc(mu_clamped);

                                const c1 = if (idx == 0 or idx == self.max_iters) 
                                    .{0, 0, 0} else Pallete[idx % Pallete.len];
                                const c2 = if (idx + 1 == self.max_iters) 
                                    .{0, 0, 0} else Pallete[(idx + 1) % Pallete.len];

                                const t = std.math.modf(mu_clamped).fpart;
                                break :blk lerp(c1, c2, t);
                            };

                            // Extrapolate color for the window
                            inline for (0..stride) |dx| {
                                if (x + dx >= self.w) break;
                                inline for (0..stride) |dy| {
                                    if (y + dy >= self.h) break;
                                    const i = ((y + dy) * self.w * 4) + ((x + dx) * 4);
                                    img_buf[i], img_buf[i+1], img_buf[i+2], img_buf[i+3] = 
                                        .{color.@"0", color.@"1", color.@"2", 255};
                                }
                            }

                            // Cancellation check - for smaller strides / region
                            // sampled with more avg iteration count must be 
                            // checked more frequently. This is done to make the UI
                            // block as little as possible.
                            //
                            // This is a trade off, the more freq we check more responsive
                            // the UI would be, at the same time it could slow down 
                            // time for compute.
                            const idx = (y * self.w * 4) + (x * 4);
                            const avg_mu: f64 = 
                                if (phase == 1) 100 else iter_stat.tot / iter_stat.count;
                            const factor: f64 = @max(1, avg_mu / 100) * (phase + 1);
                            const thresh: usize = img_buf.len / @as(usize, @trunc(factor));
                            if (idx % thresh == 0 or idx + 4 == img_buf.len - 1) {
                                component_io.sleep(.fromMicroseconds(10), .real) catch {
                                    if (optimize_level == .debug)
                                        std.log.info("Draw cancelled midway", .{});
                                    return;
                                };
                            }

                            if (optimize_level == .debug and idx == 0) {
                                std.log.info("Phase #{} cancel check done every {} " ++
                                    "pixels [avg mu: {d:.5}]", .{phase, thresh / 4, avg_mu});
                            }
                        }
                    }

                    // Paint onto canvas
                    const img = web.ImageData.new4(img_buf, self.w, self.h, null);
                    defer img.deinit();
                    ctx.?.putImageData(img, 0, 0);

                    // Log the time taken to complete the phase
                    if (optimize_level == .debug) {
                        const after = std.Io.Clock.Timestamp.untilNow(before, component_io);
                        const elapsed = after.raw.toSeconds();
                        const tot_f: f64 = @floatFromInt(self.h * self.w);
                        const from_cache_f: f64 = @floatFromInt(from_cache);
                        std.log.info("Phase #{} compute finished in {} seconds " ++
                            "[Cache hit: {d:.2}%]", .{phase, elapsed, 
                                from_cache_f / tot_f * 100});
                    }
                }

                // Cache the value after a full paint only (all phases done)
                const cached = alloc.dupe(u8, img_buf) catch {
                    std.log.err("Failed to cache canvas buffer, OOM", .{});
                    return;
                };
                if (paint_cache) |c| alloc.free(c.buf);
                paint_cache = .{.b = boundary, .h = self.h, .w = self.w, .buf = cached};
                if (optimize_level == .debug) std.log.info("Cache persisted", .{});
            }
        };

        const runner = C{.h = canvas.?.height(), .w = canvas.?.width()};
        draw_task = std.Io.async(component_io, C.run, .{runner});
    }
};
