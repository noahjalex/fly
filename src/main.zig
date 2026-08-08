const std = @import("std");

const zig_scripts = @import("zig_scripts");

const UnrecognizedFile = error{};

// Application should be named 'serve' or something obvious
// When run, it opens fileserver on specified port (only arg provided) and serves files from there.
pub fn main(init: std.process.Init) !void {
    const log_requests = false;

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

        var reader_buffer: [4096]u8 = undefined; // a 4096 byte buffer (on the stack)
        var writer_buffer: [4096]u8 = undefined;

        var stream_reader = conn.reader(init.io, &reader_buffer);
        var stream_writer = conn.writer(init.io, &writer_buffer);

        var httpServer = std.http.Server.init(
            &stream_reader.interface,
            &stream_writer.interface,
        );

        request_loop: while (true) {
            var req = httpServer.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => break :request_loop,
                else => return err,
            };

            if (log_requests) {
                std.debug.print("got: {any} {s}\n", .{
                    req.head.method,
                    req.head.target,
                });
            }

            const target = req.head.target;
            const relative_path = if (target.len == 1) "." else target[1..];

            // FILE RESPONSE HERE
            const cwd = std.Io.Dir.cwd();
            const file_or_dir = cwd.openFile(init.io, relative_path, .{ .mode = .read_only }) catch |err| {
                switch (err) {
                    error.FileNotFound => {
                        try req.respond("Not found", .{
                            .status = std.http.Status.not_found,
                        });
                        continue :request_loop;
                    },
                    else => std.debug.panic("error: {}", .{err}),
                }
            };
            defer file_or_dir.close(init.io);

            const info = try file_or_dir.stat(init.io);

            switch (info.kind) {
                .file => {
                    // write response
                    var response_buffer: [4096]u8 = undefined;

                    const file_type = mapFileType(relative_path) catch "text/plain; charset=utf-8";

                    var response = try req.respondStreaming(&response_buffer, .{
                        .respond_options = .{
                            .extra_headers = &.{
                                .{
                                    .name = "content-type",
                                    .value = file_type,
                                },
                            },
                        },
                    });

                    var file_reader = file_or_dir.reader(init.io, &.{});

                    _ = try response.writer.sendFileAll(&file_reader, .unlimited);
                    try response.end();
                    // continue :request_loop;
                },
                .directory => {
                    var dir = cwd.openDir(init.io, relative_path, .{ .iterate = true }) catch |err| {
                        std.debug.panic("opening dir: {}", .{err});
                    };
                    defer dir.close(init.io);

                    // write response
                    var response_buffer: [4096]u8 = undefined;
                    var response = try req.respondStreaming(&response_buffer, .{
                        .respond_options = .{
                            .extra_headers = &.{
                                .{
                                    .name = "content-type",
                                    .value = "text/html; charset=utf-8",
                                },
                            },
                        },
                    });

                    try writePremable(&response.writer);

                    // create a buffer that's just for the path we're constructing
                    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;

                    var iterator = dir.iterate();
                    while (try iterator.next(init.io)) |entry| {
                        var path_writer: std.Io.Writer = .fixed(&path_buffer);

                        try path_writer.writeAll(target);

                        if (!std.mem.endsWith(u8, target, "/")) {
                            try path_writer.writeAll("/");
                        }

                        try path_writer.writeAll(entry.name);

                        const entry_path = path_writer.buffered();

                        try writeEntry(&response.writer, entry_path, entry.name, entry.kind == .directory);
                    }

                    try writeClosing(&response.writer);
                    try response.end();
                },
                else => {
                    try req.respond("Bad request", .{
                        .status = std.http.Status.bad_request,
                    });
                },
            }
        }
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
    path: []const u8,
    name: []const u8,
    is_directory: bool,
) !void {
    if (is_directory) {
        try writer.print("<li><a href=\"{s}\">{s}/</a></li>\n", .{ path, name });
    } else {
        try writer.print("<li><a href=\"{s}\">{s}</a></li>\n", .{ path, name });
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

fn mapFileType(pathname: []const u8) ![]const u8 {
    const index = std.mem.findScalarLast(u8, pathname, '.') orelse return error.UnrecognizedFile;
    const extension: []const u8 = pathname[index..];

    if (std.mem.eql(u8, extension, ".md")) {
        return "text/markdown; charset=utf-8";
    } else if (std.mem.eql(u8, extension, ".html")) {
        return "text/html; charset=utf-8";
    } else if (std.mem.eql(u8, extension, ".json")) {
        return "application/json; charset=utf-8";
    } else {
        return error.UnrecognizedFile;
    }
}
