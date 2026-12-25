//! Local, same-user IPC for a document the editor has explicitly shared.
//! Each connection carries one newline-delimited JSON request and response.
//! GTK services nonblocking sockets on its own thread, where document edits
//! are serialized with user gestures and undo.
const std = @import("std");
const c = @import("c.zig").api;
const View = @import("viewport.zig").View;
const edits = @import("edits.zig");
const Document = @import("core").document.Document;

const format = @import("core").document.format;
const request_limit = 256 * 1024;
const max_clients = 8;
const timeout_us = 5 * std.time.us_per_s;

pub const Selection = union(enum) { group: u32, point: u32, clear: void };
pub const Transport = union(enum) { seek: u32, play: void, pause: void, stop: void, rest: void };

pub const Request = struct {
    workspace: []const u8,
    action: enum { inspect, set_viewport, set_timeline, select_object, edit, save_project, save_project_as, new_project, open_project },
    file_path: ?[]const u8 = null,
    revision: ?[]const u8 = null,
    view: ?View = null,
    selection: ?Selection = null,
    transport: ?Transport = null,
    operations: []const edits.Edit = &.{},
    mutation_id: ?[]const u8 = null,
    named_operations: ?[]const std.json.Value = null,
};

pub const Response = struct {
    status: enum { ok, unchanged, conflict, busy, unavailable, invalid },
    file_path: ?[]const u8 = null,
    applied_revision: ?[]const u8 = null,
    replayed: ?bool = null,
    dirty: ?bool = null,
    revision: ?[]const u8 = null,
    model: ?[]const u8 = null,
    camera: ?View = null,
    pose_frame: ?f64 = null,
    playhead: ?u32 = null,
    playing: ?bool = null,
    selection: ?Selection = null,
    message: ?[]const u8 = null,
};

pub fn relativePath(root: []const u8, path: []const u8) ?[]const u8 {
    if (root.len == 0 or root[0] != '/' or !std.mem.startsWith(u8, path, root)) return null;
    if (root.len == 1) return path[1..];
    if (path.len <= root.len or path[root.len] != '/') return null;
    return path[root.len + 1 ..];
}

/// The MCP client sends a relative name. Resolve it again at the editor,
/// including the parent of a destination that does not exist yet.
pub fn projectPath(a: std.mem.Allocator, io: std.Io, request: Request) ![]const u8 {
    const name = request.file_path orelse return error.MissingProjectPath;
    if (std.fs.path.isAbsolute(name) or !format.isProject(name) or
        std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidProjectPath;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.InvalidProjectPath;
    const full = try std.fs.path.join(a, &.{ request.workspace, name });
    const dir = std.Io.Dir.cwd();
    const path = if (request.action == .save_project_as) blk: {
        const parent = try dir.realPathFileAlloc(io, std.fs.path.dirname(full) orelse return error.InvalidProjectPath, a);
        break :blk try std.fs.path.join(a, &.{ parent, std.fs.path.basename(full) });
    } else try dir.realPathFileAlloc(io, full, a);
    if (relativePath(request.workspace, path) == null or !format.isProject(path)) return error.InvalidProjectPath;
    if (request.action == .open_project and (try dir.statFile(io, path, .{})).kind != .file) return error.InvalidProjectPath;
    return path;
}

const Client = struct {
    socket: *c.GSocket,
    last_activity: i64,
    input: std.ArrayList(u8) = .empty,
    output: ?[]u8 = null,
    sent: usize = 0,

    fn deinit(client: *Client, a: std.mem.Allocator) void {
        c.g_object_unref(client.socket);
        client.input.deinit(a);
        if (client.output) |bytes| a.free(bytes);
    }
};

// Keep receipts in the editor so a reconnecting stdio client can retry.
// A receipt identifies the commit, never a potentially large model snapshot.
const Receipt = struct {
    id: [32]u8,
    request: [32]u8,
    revision: [64]u8,
};

fn receiptDigest(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

const Handler = *const fn (*Server, std.mem.Allocator, Request) anyerror!Response;

pub const Server = struct {
    receipts: [128]Receipt = undefined,
    receipt_count: usize = 0,
    next_receipt: usize = 0,
    a: std.mem.Allocator,
    io: std.Io,
    listener: *c.GSocket,
    directory: [:0]u8,
    socket_path: [:0]u8,
    clients: std.ArrayList(Client) = .empty,
    snapshot: ?Document = null,
    project_path: ?[:0]u8 = null,
    generation: u64 = 0,

    pub fn init(a: std.mem.Allocator, io: std.Io) !Server {
        const directory = try std.fmt.allocPrintSentinel(a, "/tmp/stick-man-live-{d}-XXXXXX", .{std.c.getuid()}, 0);
        errdefer a.free(directory);
        if (c.g_mkdtemp(directory.ptr) == null) return error.LiveDirectoryFailed;
        errdefer std.Io.Dir.deleteDirAbsolute(io, directory) catch {};

        const socket_path = try std.fmt.allocPrintSentinel(a, "{s}/editor.sock", .{directory}, 0);
        errdefer a.free(socket_path);
        const listener = c.g_socket_new(c.G_SOCKET_FAMILY_UNIX, c.G_SOCKET_TYPE_STREAM, 0, null) orelse return error.LiveSocketFailed;
        errdefer c.g_object_unref(listener);
        const address = c.g_unix_socket_address_new(socket_path.ptr) orelse return error.LiveSocketFailed;
        defer c.g_object_unref(address);
        if (c.g_socket_bind(listener, address, 0, null) == 0) return error.LiveSocketFailed;
        errdefer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
        if (c.g_socket_listen(listener, null) == 0) return error.LiveSocketFailed;
        c.g_socket_set_blocking(listener, 0);
        return .{ .a = a, .io = io, .listener = listener, .directory = directory, .socket_path = socket_path };
    }

    pub fn deinit(server: *Server) void {
        if (server.snapshot) |*snapshot| snapshot.deinit();
        for (server.clients.items) |*client| client.deinit(server.a);
        server.clients.deinit(server.a);
        c.g_object_unref(server.listener);
        std.Io.Dir.deleteFileAbsolute(server.io, server.socket_path) catch {};
        std.Io.Dir.deleteDirAbsolute(server.io, server.directory) catch {};
        server.a.free(server.socket_path);
        server.a.free(server.directory);
        if (server.project_path) |path| server.a.free(path);
    }

    pub fn setPath(server: *Server, path: ?[]const u8) !void {
        const canonical = if (path) |value|
            try std.Io.Dir.cwd().realPathFileAlloc(server.io, value, server.a)
        else
            null;
        server.takePath(canonical);
    }

    pub fn takePath(server: *Server, canonical: ?[:0]u8) void {
        const old_path = server.project_path orelse "";
        if (std.mem.eql(u8, old_path, canonical orelse "")) {
            if (canonical) |value| server.a.free(value);
            return;
        }
        if (server.project_path) |old| server.a.free(old);
        server.project_path = canonical;
        server.generation += 1;
    }

    pub fn observe(server: *Server, document: *const Document) !void {
        if (server.snapshot) |*before| if (before.eql(document)) return;
        const next = try document.clone();
        if (server.snapshot) |*old| old.deinit();
        server.snapshot = next;
        server.generation += 1;
    }

    pub fn revision(server: *const Server) [64]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(server.directory);
        hash.update(std.mem.asBytes(&server.generation));
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }

    pub fn poll(server: *Server, handle: Handler) void {
        const now = c.g_get_monotonic_time();
        while (server.clients.items.len < max_clients) {
            if (c.g_socket_condition_check(server.listener, c.G_IO_IN) == 0) break;
            const socket = c.g_socket_accept(server.listener, null, null) orelse break;
            c.g_socket_set_blocking(socket, 0);
            server.clients.append(server.a, .{ .socket = socket, .last_activity = now }) catch {
                c.g_object_unref(socket);
                break;
            };
        }
        var i: usize = 0;
        while (i < server.clients.items.len) {
            const client = &server.clients.items[i];
            if (now - client.last_activity < timeout_us and server.service(client, handle)) {
                i += 1;
            } else {
                var closed = server.clients.swapRemove(i);
                closed.deinit(server.a);
            }
        }
    }

    fn service(server: *Server, client: *Client, handle: Handler) bool {
        if (client.output == null) {
            if (c.g_socket_condition_check(client.socket, c.G_IO_IN | c.G_IO_HUP | c.G_IO_ERR) == 0) return true;
            var chunk: [8192]u8 = undefined;
            const count = c.g_socket_receive(client.socket, &chunk, chunk.len, null, null);
            if (count <= 0) return false;
            const bytes = chunk[0..@intCast(count)];
            if (client.input.items.len + bytes.len > request_limit) return false;
            client.input.appendSlice(server.a, bytes) catch return false;
            if (std.mem.indexOfScalar(u8, bytes, '\n') == null) return true;

            const end = std.mem.indexOfScalar(u8, client.input.items, '\n').?;
            var arena = std.heap.ArenaAllocator.init(server.a);
            defer arena.deinit();
            const a = arena.allocator();
            const encoded = server.respond(a, client.input.items[0..end], handle) catch return false;
            client.output = server.a.dupe(u8, encoded) catch return false;
        }
        const pending = client.output.?[client.sent..];
        const count = c.g_socket_send(client.socket, pending.ptr, pending.len, null, null);
        if (count > 0) {
            client.sent += @intCast(count);
            // A large response can take many ticks. Expire stalled peers only.
            client.last_activity = c.g_get_monotonic_time();
        }
        return client.sent < client.output.?.len;
    }

    fn dispatch(server: *Server, a: std.mem.Allocator, request: Request, bytes: []const u8, handle: Handler) !Response {
        const key = request.mutation_id orelse return handle(server, a, request);
        if (request.action != .edit or key.len == 0 or key.len > 96) return error.InvalidMutationId;
        const id = receiptDigest(key);
        const fingerprint = receiptDigest(bytes);
        for (server.receipts[0..server.receipt_count]) |*receipt| {
            if (!std.mem.eql(u8, &receipt.id, &id)) continue;
            if (!std.mem.eql(u8, &receipt.request, &fingerprint)) return error.MutationIdConflict;
            // Recheck workspace access and return current state even after undo.
            var state = try handle(server, a, .{ .action = .inspect, .workspace = request.workspace });
            if (state.status == .ok) {
                state.applied_revision = &receipt.revision;
                state.replayed = true;
            }
            return state;
        }
        var state = try handle(server, a, request);
        if (state.status == .ok) {
            server.receipts[server.next_receipt] = .{
                .id = id,
                .request = fingerprint,
                .revision = server.revision(),
            };
            server.next_receipt = (server.next_receipt + 1) % server.receipts.len;
            server.receipt_count = @min(server.receipt_count + 1, server.receipts.len);
            state.applied_revision = state.revision;
            state.replayed = false;
        }
        return state;
    }

    fn respond(server: *Server, a: std.mem.Allocator, bytes: []const u8, handle: Handler) ![]const u8 {
        const response: Response = if (std.json.parseFromSliceLeaky(Request, a, bytes, .{})) |request|
            server.dispatch(a, request, bytes, handle) catch |err| .{ .status = .invalid, .message = @errorName(err) }
        else |_|
            .{ .status = .invalid, .message = "Invalid live model request." };
        // Closing the stream delimits the response.
        return std.json.Stringify.valueAlloc(a, response, .{ .emit_null_optional_fields = false });
    }
};
