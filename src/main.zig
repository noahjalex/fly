const std = @import("std");

const zig_scripts = @import("zig_scripts");

const DirectoryEntry = struct {
    name_buffer: [std.Io.Dir.max_name_bytes]u8,
    name_len: usize,
    kind: std.Io.File.Kind,

    pub fn name(self: *const DirectoryEntry) []const u8 {
        return self.name_buffer[0..self.name_len];
    }
};

const TooManyEntries = error{};

fn readEntries(io: std.Io, dir: std.Io.Dir, output: []DirectoryEntry) ![]DirectoryEntry {
    var dir_iterator = dir.iterate();
    var count: usize = 0;

    while (try dir_iterator.next(io)) |entry| {
        if (count == output.len) {
            return error.TooManyEntries;
        }

        @memcpy(
            output[count].name_buffer[0..entry.name.len],
            entry.name,
        );

        output[count].name_len = entry.name.len;
        output[count].kind = entry.kind;
        count += 1;
    }

    return output[0..count];
}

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
        std.debug.print("invalid port: {s}", .{port_text});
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
        var writer_buffer: [4096]u8 = undefined;

        var stream_reader = conn.reader(init.io, &reader_buffer);
        var stream_writer = conn.writer(init.io, &writer_buffer);
        const reader = &stream_reader.interface;
        const writer = &stream_writer.interface;

        var httpServer = std.http.Server.init(reader, writer);
        var req = try httpServer.receiveHead();
        std.debug.print("target: {s}\n", .{req.head.target});
        std.debug.print("method: {any}\n", .{req.head.method});
        std.debug.print("content-type: {?s}\n", .{req.head.content_type});
        std.debug.print("expect: {?s}\n", .{req.head.expect});

        var dir = try std.Io.Dir.cwd().openDir(init.io, ".", .{ .iterate = true });
        defer dir.close(init.io);

        var storage: [256]DirectoryEntry = undefined;
        const entries = try readEntries(init.io, dir, &storage);

        for (entries) |*entry| {
            std.debug.print(
                "{s}: {s}\n",
                .{ @tagName(entry.kind), entry.name() },
            );
        }

        // now we know stuff about the request:
        // if the method is anything other than 'GET', then uhh, dont' do that plz.
        // if you request outside of our directory, then send back like a bad request or something
        // if you request a directory (or '/'), show the list of files within that directory
        // if you request a file, return that on its own.

        std.debug.print("request: {}\n", .{req});

        try req.respond("hello there", .{});
    }
}
