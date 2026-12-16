const zx = @import("zx");

pub fn main(init: zx.Init) !void {
    var app = try zx.App.init(init, zx.allocator, .{}, {});
    defer app.deinit();
    try app.start();
}

// Need this to ensure std.log works on browser
pub const std_options = zx.std_options;
