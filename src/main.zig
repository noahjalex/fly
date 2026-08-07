const std = @import("std");

const zig_scripts = @import("zig_scripts");

// Application should be named 'serve' or something obvious
// When run, it opens fileserver on specified port (only arg provided) and serves files from there.
pub fn main(init: std.process.Init) !void {

    // parse args first
    const allocator = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(allocator);

    _ = args.next();

    const port_text = args.next() orelse {
        std.debug.print("usage: <> <port>\n", .{});
        return;
    };

    // attempt to parse into port
    const port = std.fmt.parseInt(u16, port_text, 10) catch {
        std.debug.print("invalid port: {s}", .{ port_text });
        return;
    };

    const address = try std.Io.net.IpAddress.parse("0.0.0.0", port);

    var server = try (&address).listen(init.io, .{
        .reuse_address = true,
    });
    defer server.deinit(init.io);

    std.debug.print("listening on port {d}\n", .{port});

    while (true) {
        const conn = try server.accept(init.io);
        defer conn.close(init.io);

        std.debug.print("accepted conn\n", .{});

        var reader_buffer: [4096]u8 = undefined; // a 4096 byte buffer (on the stack)
        var stream_reader = conn.reader(init.io, &reader_buffer);
        const reader = &stream_reader.interface;

        var data: [1024]u8 = undefined;
        while (true) {
            const count = try reader.readSliceShort(&data);

            if (count == 0) {
                break;
            }

            std.debug.print("received {d} bytes: {s}\n", .{
                count,
                data[0..count],
            });
        }
    }


    // const rawReq = try allocator.alloc(u8, 1024);
    //
    //
    // const httpServer = std.http.Server.init(rawReq, null);
    // httpServer.receiveHead()


    // to create a little tcp server thing.
    // get address
    // bind process to address
    // accept connections to that
    // handle them

    // want to create a file server wherever this is run
    // start by just opening a socket and attaching it to that open port?
}
