const std = @import("std");
const linux = std.os.linux;

const ConnectionType = enum { TCP, UDP };

var stopped: std.atomic.Value(bool) = .init(false);

fn handleSignal(_: linux.SIG) callconv(.c) void {
    stopped.store(true, .seq_cst);
}

fn checked(retCode: usize, fnName: []const u8) !usize {
    const err = linux.errno(retCode);
    if (err != .SUCCESS) {
        std.debug.print("syscall fail: {s} [caller: {s}]\n", .{ @tagName(err), fnName });
        return error.SyscallFailed;
    }
    return retCode;
}

fn handleTCPClient(io: std.Io, client: linux.fd_t) void {
    defer _ = linux.close(client);
    var buf: [256]u8 = undefined;
    while (true) {
        // Check for cancelation from main thread (checkpt - 1)
        io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch return;

        @memset(&buf, 0); // clear buffer before reading
        const readRetCode = linux.read(client, &buf, buf.len);

        // Check for cancelation from main thread (checkpt - 2)
        io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch return;

        if (readRetCode <= 0) break;
        const writeRetCode = linux.write(client, &buf, @intCast(readRetCode));
        _ = checked(writeRetCode, @src().fn_name ++ "::WRITE") catch {};
    }
}

pub fn main(init: std.process.Init) !void {
    const portStr = init.minimal.environ.getAlloc(init.gpa, "port") 
    catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
    defer if (portStr) |s| init.gpa.free(s);
    const port = try std.fmt.parseInt(u16, portStr orelse "7", 10);

    var iter = init.minimal.args.iterate();
    _ = iter.skip();
    const mode =
        if (iter.next()) |arg|
            if (std.mem.eql(u8, arg, "-tcp")) ConnectionType.TCP else ConnectionType.UDP
        else ConnectionType.TCP;

    // Create socket file descriptor
    const socketType: u32 = if (mode == .TCP) linux.SOCK.STREAM else linux.SOCK.DGRAM;
    const serverFd: linux.fd_t = @intCast(
        try checked(linux.socket(linux.AF.INET, socketType, 0), @src().fn_name));

    // Set socket opt reuse addr
    _ = try checked(linux.setsockopt(serverFd, linux.SOL.SOCKET, 
        linux.SO.REUSEADDR, &[_]u8{1}, @sizeOf(u32)), @src().fn_name);

    const sockaddr = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };

    _ = try checked(
        linux.bind(serverFd, @ptrCast(&sockaddr), @sizeOf(@TypeOf(sockaddr))), 
        @src().fn_name);

    // Setup interupt handler to set 'stopped' atomic variable
    const action = linux.Sigaction{
        .flags = 0,
        .mask = linux.sigemptyset(),
        .handler = .{ .handler = handleSignal },
    };
    _ = linux.sigaction(.INT, &action, null);

    // Start loop
    if (mode == .TCP) {
        try tcpLoop(init.gpa, init.io, serverFd);
    } else {
        try udpLoop(serverFd);
    }
}

fn tcpLoop(gpa: std.mem.Allocator, io: std.Io, serverFd: linux.fd_t) !void {
    defer _ = linux.close(serverFd);

    var clients: std.ArrayList(linux.fd_t) = .empty;
    defer clients.deinit(gpa);

    var group: std.Io.Group = .init;
    defer group.cancel(io);

    // Mark serverfd to be recvable
    _ = try checked(linux.listen(serverFd, 8), @src().fn_name);

    while (!stopped.load(.seq_cst)) {
        const retCode = linux.accept(serverFd, null, null);
        if (linux.errno(retCode) != .SUCCESS) {
            if (stopped.load(.seq_cst)) break else return error.SyscallFailed;
        }
        const client: linux.fd_t = @intCast(retCode);
        try clients.append(gpa, client);
        group.async(io, handleTCPClient, .{ io, client });
    }

    // Force close server and the clients
    _ = linux.close(serverFd);
    for (clients.items) |client| {
        _ = linux.shutdown(client, linux.SHUT.RDWR);
    }
}

fn udpLoop(serverFd: linux.fd_t) !void {
    defer _ = linux.close(serverFd); 

    while (!stopped.load(.seq_cst)) {
        var buf: [256]u8 = undefined;
        @memset(&buf, 0);

        var sockaddr: linux.sockaddr.in = undefined;
        var len: u32  = @sizeOf(linux.sockaddr.in);

        const readRetCode = linux.recvfrom(serverFd, &buf, buf.len, 0, 
            @ptrCast(&sockaddr), &len);
        if (stopped.load(.seq_cst)) break; // checkpt - 1
        _ = checked(readRetCode, @src().fn_name ++ "::READ") catch continue;

        if (readRetCode <= 0) continue;

        const writeRetCode = linux.sendto(serverFd, buf[0..readRetCode].ptr, 
                readRetCode, 0, @ptrCast(&sockaddr), len);
        if (stopped.load(.seq_cst)) break; // checkpt - 2
        _ = checked(writeRetCode, @src().fn_name ++ "::WRITE") catch continue;
    }
}
