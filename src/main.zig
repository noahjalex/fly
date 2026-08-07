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
        std.debug.print("got: {any} {s}\n", .{ req.head.method, req.head.target });

        var response_buffer: [4096]u8 = undefined;
        var response = try req.respondStreaming(&response_buffer, .{
            .respond_options = .{
                .keep_alive = false,
                .extra_headers = &.{
                    .{
                        .name = "content-type",
                        .value = "text/html; charset=utf-8",
                    },
                },
            },
        });

        // read directries
        var dir = try std.Io.Dir.cwd().openDir(init.io, ".", .{ .iterate = true });
        defer dir.close(init.io);

        var storage: [256]DirectoryEntry = undefined;
        const entries = try readEntries(init.io, dir, &storage);

        try writePremable(&response.writer);

        for (entries) |*entry| {
            try writeEntry(&response.writer, entry.name(), entry.kind == .directory);
        }

        try writeClosing(&response.writer);
        try response.end();

        // now we know stuff about the request:
        // if the method is anything other than 'GET', then uhh, dont' do that plz.
        // if you request outside of our directory, then send back like a bad request or something
        // if you request a directory (or '/'), show the list of files within that directory
        // if you request a file, return that on its own.
    }
}

fn writePremable(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="UTF-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\<title>Page Title</title>
        \\</head>
        \\<body>
        \\<ul>
    );
}

fn writeEntry(
    writer: *std.Io.Writer,
    name: []const u8,
    is_directory: bool,
) !void {
    if (is_directory) {
        try writer.print("<li>{s}/</li>\n", .{name});
    } else {
        try writer.print("<li>{s}</li>\n", .{name});
    }
}

fn writeClosing(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\</ul>
        \\</body>
        \\</html>
        \\
    );
}
