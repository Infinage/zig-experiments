const std = @import("std");
const posix = std.posix;

const ConnectionType = enum { TCP, UDP };

pub fn main(init: std.process.Init) !u8 {
    // If no port provided (port=<port> ./echo), assume default port as 7
    const portStr = init.minimal.environ.getPosix("port") orelse "7";
    const port = try std.fmt.parseInt(u16, portStr, 10);

    var mode = ConnectionType.TCP;
    var iter = init.minimal.args.iterate();
    _ = iter.skip(); // 1st arg is binary name
    const arg = iter.next();
    if (arg) |a| {
        if (std.mem.eql(u8, a, "-u") or std.mem.eql(u8, a, "--udp")) {
            mode = ConnectionType.UDP;
        } else {
            std.debug.print("Usage: [port=<port>] ./echo [-u|--udp]\n", .{});
            return 1;
        }
    }

    // Setup a signalfd to intercept '^C's and stop server
    var mask: posix.sigset_t = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    _ = posix.sigprocmask(posix.SIG.BLOCK, &mask, null);
    const rc = try posix.signalfd(-1, &mask, 0);
    if (posix.errno(rc) != .SUCCESS) return error.SignalHandlerFail;
    const sig_fd: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(sig_fd);

    const ipAddr = try std.Io.net.IpAddress.parse("127.0.0.1", port);

    switch (mode) {
        .TCP => {
            var server = ipAddr.listen(init.io, .{ .reuse_address = true }) 
            catch |err|  switch (err) {
                error.AccessDenied => { 
                    std.debug.print("Port {} requires admin, " ++ 
                        "try `port=<port> ./echo instead`\n", .{port});
                    return 1;
                },
                else => return err,
            };
            defer server.deinit(init.io);

            // Server socket is blocking, but we can poll before we 'accept'
            var pollFds = [_]posix.pollfd{
                .{.fd = sig_fd, .events = posix.POLL.IN, .revents = 0 },
                .{.fd = server.socket.handle, .events = posix.POLL.IN, .revents = 0 },
            };

            // Maximum concurent connections allowed in TCP mode
            // Can handle so many more by going fully async
            var sem: std.Io.Semaphore = .{ .permits = 8 };

            var group: std.Io.Group = .init;
            defer group.cancel(init.io);

            // Loop until interupt or server crashes in trying to accept a con
            while (true) {
                _ = try posix.poll(&pollFds, -1);
                if (pollFds[0].revents & posix.POLL.IN != 0) break; 
                if (pollFds[1].revents & posix.POLL.IN != 0) {
                    try sem.wait(init.io); // one less worker
                    errdefer sem.post(init.io);
                    const client = try server.accept(init.io);
                    group.async(init.io, handleTCPClient, .{init.io, client, &sem});
                }
            }
        },

        .UDP => {
            var server = try ipAddr.bind(init.io, .{.mode = .dgram, .protocol = .udp });
            defer server.close(init.io);

            // Much simpler flow here, listen for interupts or incoming on server
            // UDP is stateless, server received object already contains address 
            // to send back on.
            var pollFds = [_]posix.pollfd{
                .{.fd = sig_fd, .events = posix.POLL.IN, .revents = 0},
                .{.fd = server.handle, .events = posix.POLL.IN, .revents = 0},
            };

            var buf: [256]u8 = undefined;
            while (true) {
                _ = try posix.poll(&pollFds, -1);
                if (pollFds[0].revents & posix.POLL.IN != 0) break;
                if (pollFds[1].revents & posix.POLL.IN != 0) {
                    const inc = try server.receive(init.io, &buf);
                    try server.send(init.io, &inc.from, inc.data);
                }
            }
        },
    }

    return 0;
}

fn handleTCPClient(io: std.Io, accepted: std.Io.net.Stream, sem: *std.Io.Semaphore) void {
    defer sem.post(io); // Post worker as available

    var client = accepted;
    defer client.close(io);

    var rbuf: [256]u8 = undefined;
    var reader = client.reader(io, &rbuf);

    var wbuf: [256]u8 = undefined;
    var writer = client.writer(io, &wbuf);

    // Group async is stringent on return types, so we handle 
    // it simply by breaking out.
    while (true) {
        io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch break;
        _ = reader.interface.stream(&writer.interface, .unlimited) catch break;
        writer.interface.flush() catch break;
    }
}
