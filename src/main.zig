const std = @import("std");

const zig_scripts = @import("zig_scripts");

const UnrecognizedFile = error{};

// Application should be named 'serve' or something obvious
// When run, it opens fileserver on specified port (only arg provided) and serves files from there.
pub fn main(init: std.process.Init) !void {
    const log_requests = false;
    const max_conn_count = 5;
    const host = "0.0.0.0";

    // parse args first
    const allocator = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(allocator);

    const script_name = args.next().?;
    const port_text = args.next() orelse {
        std.debug.print("usage: {s} <port>\n", .{script_name});
        return;
    };

    // attempt to parse into port
    const port = std.fmt.parseInt(u16, port_text, 10) catch {
        std.debug.print("invalid port: {s}", .{port_text});
        return;
    };

    const address = try std.Io.net.IpAddress.parse(host, port);

    var server = try (&address).listen(init.io, .{
        .reuse_address = true,
    });
    defer server.deinit(init.io);

    std.debug.print("listening on port {d}\n", .{port});

    var slots: std.Io.Semaphore = .{
        .permits = max_conn_count,
    };

    while (true) {
        slots.waitUncancelable(init.io);

        const conn = server.accept(init.io) catch |err| {
            slots.post(init.io);
            return err;
        };

        const thread = std.Thread.spawn(.{}, connectionWorker, .{ conn, init.io, log_requests, &slots }) catch |err| {
            conn.close(init.io);
            slots.post(init.io);
            return err;
        };

        thread.detach();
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

fn connectionWorker(conn: std.Io.net.Stream, io: std.Io, log_requests: bool, slots: *std.Io.Semaphore) void {
    defer slots.post(io);
    defer conn.close(io);

    handleConnection(conn, io, log_requests) catch |err| {
        std.debug.print("connection error: {}\n", .{err});
    };
}

fn handleConnection(conn: std.Io.net.Stream, io: std.Io, log_requests: bool) !void {
    // Setup read and write buffers to handle response
    var reader_buffer: [4096]u8 = undefined;
    var writer_buffer: [4096]u8 = undefined;

    var stream_reader = conn.reader(io, &reader_buffer);
    var stream_writer = conn.writer(io, &writer_buffer);

    var httpServer = std.http.Server.init(
        &stream_reader.interface,
        &stream_writer.interface,
    );

    request_loop: while (true) {
        var req = httpServer.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing, error.ReadFailed => break :request_loop,
            else => return err,
        };

        if (log_requests) {
            std.debug.print("got: {any} {s}\n", .{
                req.head.method,
                req.head.target,
            });
        }

        const target = req.head.target;
        // Remove any query strings from path (not supported)
        const index_of_end_of_path = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        const relative_path = if (target.len == 1) "." else target[1..index_of_end_of_path];

        const cwd = std.Io.Dir.cwd();
        const info = cwd.statFile(io, relative_path, .{}) catch |err| {
            switch (err) {
                error.FileNotFound => {
                    try req.respond("Not found", .{ .status = .not_found });
                    continue :request_loop;
                },
                else => return err,
            }
        };

        // Process based on whether it's directory or file; respond bad request otherwise
        switch (info.kind) {
            .file => {
                const file = try cwd.openFile(io, relative_path, .{
                    .mode = .read_only,
                });
                defer file.close(io);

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
                var file_reader = file.reader(io, &.{});
                _ = try response.writer.sendFileAll(&file_reader, .unlimited);
                try response.end();
            },
            .directory => {
                var dir = cwd.openDir(io, relative_path, .{ .iterate = true }) catch |err| {
                    std.debug.panic("opening dir: {}", .{err});
                };
                defer dir.close(io);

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

                // Create a buffer that's just for the path we're constructing
                var path_buffer: [std.fs.max_path_bytes]u8 = undefined;

                var iterator = dir.iterate();
                while (try iterator.next(io)) |entry| {
                    var path_writer: std.Io.Writer = .fixed(&path_buffer);

                    // Should start with '/'
                    if (!std.mem.startsWith(u8, relative_path, "/")) {
                        try path_writer.writeAll("/");
                    }

                    try path_writer.writeAll(relative_path);

                    // Path up to this point should end with '/'
                    if (!std.mem.endsWith(u8, relative_path, "/")) {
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
