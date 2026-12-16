const std = @import("std");
const ziex = @import("ziex");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "Mandelbrot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .optimize = optimize,
            .target = target,
        }),
    });

    _ = try ziex.init(b, exe, .{});
}
