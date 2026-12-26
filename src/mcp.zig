//! Local MCP stdio transport. The editor and the server share Zig's native
//! project codec and edit operations. The editor socket remains opt-in.
const std = @import("std");
const rpc = @import("mcp_codec");
const tools = @import("mcp_tools.zig");
const c = @import("c.zig").api;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const protocol_version = "2025-11-25";
const max_message_bytes = 8 * 1024 * 1024;
const poll_interval_ms = 100;
const max_watchers = 64;
const empty = struct {};
const guide = @embedFile("modeling.md");
const guide_resource = .{ .uri = "stickman://guide/modeling", .name = "Stick Man modeling", .mimeType = "text/markdown" };

const Watch = struct {
    id: [6]u8,
    revision: [64]u8,
};

const Wait = struct {
    id: Value,
    model: Watch,
    deadline: i64,
};

const Server = struct {
    a: Allocator,
    io: std.Io,
    root: []const u8,
    writer: *std.Io.Writer,
    tools_result: Value,
    initialized: bool = false,
    watches: std.ArrayList(Watch) = .empty,
    waits: std.ArrayList(Wait) = .empty,

    fn deinit(server: *Server) void {
        for (server.waits.items) |wait| server.freeId(wait.id);
        server.waits.deinit(server.a);
        server.watches.deinit(server.a);
    }

    fn context(server: Server, a: Allocator) tools.Context {
        return .{ .a = a, .export_allocator = @import("core").fileExportAllocator(server.a), .io = server.io, .root = server.root };
    }

    fn emit(server: Server, payload: anytype) !void {
        try std.json.Stringify.value(payload, .{ .emit_null_optional_fields = false }, server.writer);
        try server.writer.writeByte('\n');
        try server.writer.flush();
    }

    fn result(server: Server, id: Value, value: anytype) !void {
        try server.emit(.{ .jsonrpc = "2.0", .id = id, .result = value });
    }

    fn rpcError(server: Server, id: Value, code: i32, message: []const u8) !void {
        try server.emit(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
    }

    fn toolError(server: Server, id: Value, message: []const u8) !void {
        try server.result(id, .{ .isError = true, .content = .{.{ .type = "text", .text = message }} });
    }

    fn toolResult(server: Server, a: Allocator, id: Value, data: tools.Result) !void {
        switch (data) {
            .json => |value| {
                const text = try std.json.Stringify.valueAlloc(a, value, .{});
                try server.result(id, .{ .structuredContent = value, .content = .{.{ .type = "text", .text = text }} });
            },
            .image => |image| {
                const encoder = std.base64.standard.Encoder;
                const buffer = try a.alloc(u8, encoder.calcSize(image.bytes.len));
                const text = if (image.path) |path|
                    try std.fmt.allocPrint(a, "Saved preview to {s} (model revision {s})", .{ path, image.revision })
                else
                    try std.fmt.allocPrint(a, "Preview of model revision {s}", .{image.revision});
                try server.result(id, .{ .content = .{
                    .{ .type = "text", .text = text },
                    .{ .type = "image", .mimeType = "image/png", .data = encoder.encode(buffer, image.bytes) },
                } });
            },
        }
    }

    fn handleLine(server: *Server, a: Allocator, line: []const u8) !void {
        const source = tools.parse(a, line) catch return server.rpcError(.null, -32700, "Parse error");
        const msg = rpc.parseFromValue(source) catch return server.rpcError(.null, -32600, "Invalid request");
        switch (msg) {
            .notification => |notice| {
                if (std.mem.eql(u8, notice.method, "notifications/cancelled")) {
                    const params = notice.params orelse return;
                    const id = tools.get(params, "requestId") orelse return;
                    for (server.waits.items, 0..) |wait, index| {
                        if (!sameId(id, wait.id)) continue;
                        server.freeId(server.waits.swapRemove(index).id);
                        break;
                    }
                }
            },
            .request => |request| {
                const id: Value = switch (request.id) {
                    .string => |s| .{ .string = s },
                    .integer => |i| .{ .integer = i },
                };
                const method = request.method;
                const params = request.params orelse .null;
                if (std.mem.eql(u8, method, "initialize")) {
                    if (server.initialized) return server.rpcError(id, -32600, "Already initialized");
                    const version = tools.requiredString(params, "protocolVersion") catch return server.rpcError(id, -32602, "Missing protocol version");
                    server.initialized = true;
                    return server.result(id, .{
                        .protocolVersion = negotiate(version),
                        .capabilities = .{ .tools = .{ .listChanged = false }, .resources = .{ .subscribe = true, .listChanged = false } },
                        .serverInfo = .{ .name = "Stick Man", .version = "0.6.0" },
                        .instructions = "Start with modeling_guide. Call sessions for shared live: paths. Check model_info and model_preview before model_edit with expected_revision.",
                    });
                }
                if (std.mem.eql(u8, method, "ping")) return server.result(id, empty{});
                if (!server.initialized) return server.rpcError(id, -32002, "Initialize before using the server");
                if (std.mem.eql(u8, method, "tools/list")) return server.result(id, server.tools_result);
                if (std.mem.eql(u8, method, "tools/call")) return server.handleTool(a, id, params);
                if (std.mem.eql(u8, method, "resources/list")) return server.result(id, .{ .resources = .{guide_resource} });
                if (std.mem.eql(u8, method, "resources/templates/list")) return server.result(id, .{ .resourceTemplates = .{.{
                    .uriTemplate = "stickman://live/{session_id}",
                    .name = "Shared Stick Man project",
                    .mimeType = "application/json",
                }} });
                if (std.mem.startsWith(u8, method, "resources/")) return server.resource(a, id, method, params);
                return server.rpcError(id, -32601, "Method not found");
            },
            .response, .error_response => {},
        }
    }

    fn freeId(server: Server, id: Value) void {
        if (id == .string) server.a.free(id.string);
    }

    fn definition(server: Server, tool: tools.Tool) Value {
        for (tools.get(server.tools_result, "tools").?.array.items) |schema| {
            if (std.mem.eql(u8, tools.string(tools.get(schema, "name")).?, @tagName(tool))) return schema;
        }
        unreachable;
    }

    fn modelingGuide(server: Server, a: Allocator, id: Value, args: Value) !void {
        if (tools.get(args, "tool") != null) {
            if (tools.get(args, "topic") != null) return server.toolError(id, "Choose tool or topic.");
            const name = tools.string(tools.get(args, "tool")) orelse return server.toolError(id, "Supply a tool name.");
            const tool = tools.lookup(name) orelse return server.toolError(id, "Unknown tool.");
            return server.toolResult(a, id, .{ .json = server.definition(tool) });
        }
        const topic = if (tools.get(args, "topic")) |value|
            tools.string(value) orelse return server.toolError(id, "Supply a topic name.")
        else
            "start";
        var sections = std.mem.splitSequence(u8, guide, "\n## ");
        _ = sections.next();
        while (sections.next()) |section| {
            const title = std.mem.sliceTo(section, '\n');
            if (std.mem.eql(u8, title, topic))
                return server.result(id, .{ .content = .{.{ .type = "text", .text = section[title.len + 1 ..] }} });
        }
        return server.toolError(id, "Choose start, workflow, surfaces or timeline.");
    }

    fn validateArguments(server: Server, tool: tools.Tool, args: Value) bool {
        const schema = server.definition(tool);
        const input = tools.get(schema, "inputSchema").?;
        const allowed = tools.get(input, "properties").?;
        if (args == .object) {
            var fields = args.object.iterator();
            while (fields.next()) |entry| if (allowed.object.get(entry.key_ptr.*) == null) return false;
        } else if (args != .null) return false;
        if (tools.get(input, "required")) |required| {
            for (required.array.items) |key| if (tools.get(args, key.string) == null) return false;
        }
        return true;
    }

    fn handleTool(server: *Server, a: Allocator, id: Value, params: Value) !void {
        const name = tools.requiredString(params, "name") catch return server.rpcError(id, -32602, "Missing tool name");
        const tool = tools.lookup(name) orelse return server.rpcError(id, -32602, "Unknown tool");
        var args = tools.get(params, "arguments") orelse .null;
        // model_wait uses revision as a cursor. Normalize legacy guards at the boundary.
        if (tool != .model_wait and args == .object) {
            if (args.object.fetchOrderedRemove("revision")) |legacy| {
                if (args.object.contains("expected_revision")) return server.toolError(id, "Supply only one revision guard.");
                // Earlier preview schemas explicitly defaulted revision to null.
                if (tool != .model_preview or legacy.value != .null)
                    try args.object.put(a, "expected_revision", legacy.value);
            }
        }
        if (!server.validateArguments(tool, args)) return server.toolError(id, "Input validation error.");
        if (tool == .modeling_guide) return server.modelingGuide(a, id, args);
        if (tool == .model_wait) {
            if (server.waits.items.len >= max_watchers) return server.toolError(id, "Too many pending model waits.");
            const path = tools.requiredString(args, "path") catch return server.toolError(id, "Supply a live model path.");
            const session = tools.sessionId(path, tools.live_prefix) orelse return server.toolError(id, "Use a live: ID returned by sessions.");
            const revision = tools.requiredRevision(args, "revision") catch return server.toolError(id, "Invalid model revision.");
            const duration = tools.timeout(args) catch return server.toolError(id, "Timeout must be between 0 and 30 seconds.");
            const deadline = c.g_get_monotonic_time() + duration;
            const owned_id: Value = if (id == .string) .{ .string = try server.a.dupe(u8, id.string) } else id;
            errdefer server.freeId(owned_id);
            try server.waits.append(server.a, .{ .id = owned_id, .model = .{ .id = session[0..6].*, .revision = revision[0..64].* }, .deadline = deadline });
            return;
        }
        var ctx = server.context(a);
        const value = ctx.call(tool, args) catch |err| return server.toolError(id, ctx.errorText(err));
        try server.toolResult(a, id, value);
    }

    fn resource(server: *Server, a: Allocator, request_id: Value, method: []const u8, params: Value) !void {
        const reading = std.mem.eql(u8, method, "resources/read");
        const subscribing = std.mem.eql(u8, method, "resources/subscribe");
        const unsubscribing = std.mem.eql(u8, method, "resources/unsubscribe");
        if (!reading and !subscribing and !unsubscribing) return server.rpcError(request_id, -32601, "Method not found");
        const uri = tools.requiredString(params, "uri") catch return server.rpcError(request_id, -32602, "Missing resource URI");
        if (reading and std.mem.eql(u8, uri, guide_resource.uri))
            return server.result(request_id, .{ .contents = .{.{ .uri = uri, .mimeType = guide_resource.mimeType, .text = guide }} });
        const id = tools.sessionId(uri, tools.resource_prefix) orelse return server.rpcError(request_id, -32602, "Invalid live resource URI");
        for (server.watches.items, 0..) |watch, index| {
            if (!std.mem.eql(u8, &watch.id, id)) continue;
            if (unsubscribing) _ = server.watches.swapRemove(index);
            if (!reading) return server.result(request_id, empty{});
        }
        if (unsubscribing) return server.result(request_id, empty{});
        var ctx = server.context(a);
        const response = ctx.editor(id, .{ .action = "inspect" }) catch |err| return server.rpcError(request_id, -32002, ctx.errorText(err));
        if (subscribing) {
            if (server.watches.items.len >= max_watchers) return server.rpcError(request_id, -32002, "Too many resource subscriptions.");
            const revision = try tools.requiredString(response, "revision");
            if (revision.len != 64) return error.InvalidRevision;
            try server.watches.append(server.a, .{ .id = id[0..6].*, .revision = revision[0..64].* });
            return server.result(request_id, empty{});
        }
        const path = try std.mem.concat(a, u8, &.{ tools.live_prefix, id });
        const model = try ctx.editorModel(path, response);
        const text = try std.json.Stringify.valueAlloc(a, model, .{});
        return server.result(request_id, .{ .contents = .{.{ .uri = uri, .mimeType = "application/json", .text = text }} });
    }

    fn notify(server: Server, id: []const u8) !void {
        var buf: [64]u8 = undefined;
        const uri = try std.fmt.bufPrint(&buf, "{s}{s}", .{ tools.resource_prefix, id });
        try server.emit(.{ .jsonrpc = "2.0", .method = "notifications/resources/updated", .params = .{ .uri = uri } });
    }

    fn pollLive(server: *Server) !void {
        var index: usize = 0;
        while (index < server.watches.items.len) {
            var arena = std.heap.ArenaAllocator.init(server.a);
            defer arena.deinit();
            var ctx = server.context(arena.allocator());
            const watch = &server.watches.items[index];
            const response = ctx.editor(&watch.id, .{ .action = "inspect", .revision = &watch.revision }) catch |err| {
                if (err == error.LiveUnavailable) {
                    try server.notify(&watch.id);
                    _ = server.watches.swapRemove(index);
                } else index += 1;
                continue;
            };
            if (tools.string(tools.get(response, "revision"))) |revision| {
                if (revision.len == 64 and !std.mem.eql(u8, &watch.revision, revision)) {
                    @memcpy(&watch.revision, revision);
                    try server.notify(&watch.id);
                }
            }
            index += 1;
        }

        index = 0;
        while (index < server.waits.items.len) {
            var arena = std.heap.ArenaAllocator.init(server.a);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = server.context(a);
            const wait = server.waits.items[index];
            const response = ctx.editor(&wait.model.id, .{ .action = "inspect", .revision = &wait.model.revision }) catch |err| {
                try server.toolError(wait.id, ctx.errorText(err));
                server.freeId(server.waits.swapRemove(index).id);
                continue;
            };
            if (tools.get(response, "model") != null) {
                const path = try std.mem.concat(a, u8, &.{ tools.live_prefix, &wait.model.id });
                const model = try ctx.editorModel(path, response);
                try server.toolResult(a, wait.id, .{ .json = try tools.json(a, .{ .changed = true, .model = model }) });
            } else if (c.g_get_monotonic_time() >= wait.deadline) {
                try server.toolResult(a, wait.id, .{ .json = try tools.json(a, .{ .changed = false }) });
            } else {
                index += 1;
                continue;
            }
            server.freeId(server.waits.swapRemove(index).id);
        }
    }

    fn loop(server: *Server) !void {
        var partial: std.ArrayList(u8) = .empty;
        defer partial.deinit(server.a);
        var buffer: [8192]u8 = undefined;
        var dropping_line = false;
        var poller = [_]std.c.pollfd{.{ .fd = 0, .events = std.c.POLL.IN, .revents = 0 }};
        while (true) {
            const timeout_ms: c_int = if (server.waits.items.len != 0 or server.watches.items.len != 0) poll_interval_ms else -1;
            const ready = std.c.poll(&poller, poller.len, timeout_ms);
            if (ready < 0) {
                if (std.c.errno(ready) == .INTR) continue;
                return error.StdinPollFailed;
            }
            if (ready > 0) {
                const size = std.c.read(0, &buffer, buffer.len);
                if (size < 0) {
                    if (std.c.errno(size) == .INTR) continue;
                    return error.StdinReadFailed;
                }
                if (size == 0) return;
                var lines = std.mem.splitScalar(u8, buffer[0..@intCast(size)], '\n');
                while (lines.next()) |piece| {
                    if (!dropping_line) {
                        if (partial.items.len + piece.len > max_message_bytes) {
                            partial.clearRetainingCapacity();
                            dropping_line = true;
                            try server.rpcError(.null, -32700, "Message exceeds the input limit");
                        } else try partial.appendSlice(server.a, piece);
                    }
                    if (lines.index == null) break;
                    if (!dropping_line and partial.items.len != 0) {
                        var arena = std.heap.ArenaAllocator.init(server.a);
                        defer arena.deinit();
                        try server.handleLine(arena.allocator(), partial.items);
                    }
                    partial.clearRetainingCapacity();
                    dropping_line = false;
                }
            }
            if (server.waits.items.len != 0 or server.watches.items.len != 0) try server.pollLive();
        }
    }
};

fn negotiate(requested: []const u8) []const u8 {
    for ([_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", protocol_version }) |version| {
        if (std.mem.eql(u8, requested, version)) return version;
    }
    return protocol_version;
}

fn sameId(a: Value, b: Value) bool {
    return switch (a) {
        .integer => b == .integer and a.integer == b.integer,
        .string => b == .string and std.mem.eql(u8, a.string, b.string),
        else => false,
    };
}

fn loadCatalog(a: Allocator) !Value {
    const stored = try tools.parse(a, @embedFile("mcp-tools.json"));
    const shared = tools.get(stored, "editDefinitions").?.object;
    const catalog = tools.get(stored, "tools").?;
    for (catalog.array.items) |*tool| {
        const input = tool.object.getPtr("inputSchema").?;
        const properties = tools.get(input.*, "properties").?;
        if (tools.get(properties, "operations") == null) continue;
        var definitions = if (tools.get(input.*, "$defs")) |value| value.object else std.json.ObjectMap{};
        var iter = shared.iterator();
        while (iter.next()) |entry| {
            try definitions.put(a, entry.key_ptr.*, entry.value_ptr.*);
        }
        try input.object.put(a, "$defs", .{ .object = definitions });
    }
    return tools.json(a, .{ .tools = catalog });
}

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len != 2 or !std.mem.eql(u8, args[0], "--workspace")) {
        std.debug.print("Usage: stick-man --mcp --workspace DIRECTORY\n", .{});
        return error.InvalidArguments;
    }
    const a = init.gpa;
    const io = init.io;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, args[1], a);
    defer a.free(root);
    const directory = try std.Io.Dir.openDirAbsolute(io, root, .{});
    directory.close(io);
    var catalog_memory = std.heap.ArenaAllocator.init(a);
    defer catalog_memory.deinit();
    const catalog = try loadCatalog(catalog_memory.allocator());
    var output: [16 * 1024]u8 = undefined;
    var buffered = std.Io.File.stdout().writerStreaming(io, &output);
    var server: Server = .{ .a = a, .io = io, .root = root, .writer = &buffered.interface, .tools_result = catalog };
    defer server.deinit();
    try server.loop();
}
