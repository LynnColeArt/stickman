//! Stick Man tool operations shared by the native stdio server.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const c = @import("c.zig").api;
const live = @import("live.zig");
const edits = @import("edits.zig");
const viewport = @import("viewport.zig");
const Document = core.document.Document;
const format = core.document.format;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Dir = std.Io.Dir;

pub const Tool = enum {
    modeling_guide,
    model_stats,
    surface_sample,
    sessions,
    model_wait,
    model_new,
    model_info,
    set_viewport,
    timeline,
    selection_set,
    objects,
    project_save,
    project_save_as,
    project_new,
    project_open,
    model_edit,
    model_preview,
    model_export,
};

// Accept pre-Studio names without sending duplicate edit schemas to every client.
pub fn lookup(name: []const u8) ?Tool {
    const legacy = std.StaticStringMap(Tool).initComptime(.{
        .{ "list_live_models", .sessions },
        .{ "create_model", .model_new },
        .{ "inspect_model", .model_info },
        .{ "edit_model", .model_edit },
        .{ "render_preview", .model_preview },
        .{ "set_timeline", .timeline },
        .{ "find_objects", .objects },
        .{ "select_object", .selection_set },
        .{ "save_project", .project_save },
        .{ "save_project_as", .project_save_as },
        .{ "open_project", .project_open },
        .{ "new_project", .project_new },
        .{ "wait_for_model_change", .model_wait },
        .{ "export_glb", .model_export },
    });
    return std.meta.stringToEnum(Tool, name) orelse legacy.get(name);
}

pub const Result = union(enum) {
    json: Value,
    image: struct { path: ?[]const u8, bytes: []const u8, revision: []const u8 },
};

pub fn get(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

pub fn string(value: ?Value) ?[]const u8 {
    const val = value orelse return null;
    return if (val == .string) val.string else null;
}

pub fn json(a: Allocator, value: anytype) !Value {
    return parse(a, try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false }));
}

pub fn sessionId(path: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const id = path[prefix.len..];
    if (id.len != 6) return null;
    for (id) |ch| {
        if (!std.ascii.isAlphanumeric(ch)) return null;
    }
    return id;
}

pub const live_prefix = "live:";
pub const resource_prefix = "stickman://live/";

fn revision(a: Allocator, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn field(args: Value, key: []const u8) Value {
    return get(args, key) orelse .null;
}

pub fn requiredString(args: Value, key: []const u8) ![]const u8 {
    return string(get(args, key)) orelse error.InvalidArgument;
}

pub fn requiredRevision(args: Value, key: []const u8) ![]const u8 {
    const value = try requiredString(args, key);
    if (value.len != 64) return error.InvalidRevision;
    for (value) |ch| if (!(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'))) return error.InvalidRevision;
    return value;
}

fn frameValue(value: Value) !u32 {
    if (value != .integer or value.integer < 1 or value.integer > std.math.maxInt(u32)) return error.InvalidArgument;
    return @intCast(value.integer);
}

fn optionalBool(value: Value) !bool {
    return switch (value) {
        .null => false,
        .bool => value.bool,
        else => error.InvalidArgument,
    };
}

pub fn timeout(args: Value) !i64 {
    const value = field(args, "timeout_seconds");
    const seconds: f64 = switch (value) {
        .null => 20,
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => return error.InvalidArgument,
    };
    if (!std.math.isFinite(seconds) or seconds < 0 or seconds > 30) return error.InvalidArgument;
    return @intFromFloat(seconds * std.time.us_per_s);
}

pub const Context = struct {
    export_allocator: Allocator,
    a: Allocator,
    io: std.Io,
    root: []const u8,
    detail: ?[]const u8 = null,

    fn fail(ctx: *Context, text: []const u8) error{ToolFailed} {
        ctx.detail = text;
        return error.ToolFailed;
    }

    pub fn errorText(ctx: Context, err: anyerror) []const u8 {
        return ctx.detail orelse switch (err) {
            error.InvalidArgument, error.InvalidPitch, error.InvalidYaw, error.InvalidTarget, error.InvalidZoom, error.InvalidFrame => "Input validation error.",
            error.InvalidRevision => "Supply expected_revision from the latest model_info.",
            error.InvalidProjectPath => "Use a workspace-relative path with the expected extension.",
            error.PathAlreadyExists => "A file already exists at that path.",
            error.FileNotFound => "Project file or output directory does not exist.",
            error.LiveUnavailable => "The editor is no longer sharing this model or it is outside this workspace.",
            error.LiveTimeout => "The editor did not answer. Try again when it is responsive.",
            error.InvalidLiveId => "Use a live: ID returned by sessions.",
            error.WorkspaceBusy => "Another project write is in progress. Try again.",
            else => @errorName(err),
        };
    }

    fn resolvedPath(ctx: Context, name: []const u8, suffix: ?[]const u8, new: bool) ![]const u8 {
        if (name.len == 0 or std.fs.path.isAbsolute(name) or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidProjectPath;
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..") or part.len == 0) return error.InvalidProjectPath;
        if (!suffixMatches(name, suffix)) return error.InvalidProjectPath;
        const full = try std.fs.path.join(ctx.a, &.{ ctx.root, name });
        const canonical = if (new) blk: {
            const parent = try Dir.cwd().realPathFileAlloc(ctx.io, std.fs.path.dirname(full) orelse return error.InvalidProjectPath, ctx.a);
            break :blk try std.fs.path.join(ctx.a, &.{ parent, std.fs.path.basename(full) });
        } else try Dir.cwd().realPathFileAlloc(ctx.io, full, ctx.a);
        if (live.relativePath(ctx.root, canonical) == null or !suffixMatches(canonical, suffix)) return error.InvalidProjectPath;
        return canonical;
    }

    fn doEdits(ctx: *Context, doc: *Document, operations: Value) !void {
        const batch = try wireEdits(ctx.a, operations);
        if (edits.applyNamed(ctx.a, doc, batch, .{ .io = ctx.io, .root = ctx.root })) |failure| {
            return ctx.fail(try std.fmt.allocPrint(ctx.a, "Edit {d} ({s}): {s}", .{ failure.index, failure.name, @errorName(failure.cause) }));
        }
    }

    fn fileTool(ctx: *Context, tool: Tool, name: []const u8, args: Value) !Result {
        const creating = tool == .model_new;
        const path = try ctx.resolvedPath(name, null, creating);
        var source: []const u8 = "";
        var doc: Document = .{ .symmetry = false };
        defer doc.deinit();
        if (!creating) {
            source = try readProject(ctx, path);
            if (tool == .model_edit and !std.mem.eql(u8, try requiredRevision(args, "expected_revision"), try revision(ctx.a, source)))
                return ctx.fail("The project has changed. Inspect it again before editing.");
            doc = try Document.decode(ctx.a, source);
        }
        if (tool != .model_info) try ctx.doEdits(&doc, field(args, "operations"));
        const encoded = try doc.encode(ctx.a);
        const saved = if (tool == .model_info) source else if (format.compressedPath(path)) try format.pack(ctx.a, encoded) else encoded;
        if (tool != .model_info) {
            const workspace = try ctx.lockWorkspace();
            defer workspace.close(ctx.io);
            const replacing = tool == .model_edit;
            if (replacing and !std.mem.eql(u8, try readProject(ctx, path), source))
                return ctx.fail("The project changed during the edit. Inspect it again before retrying.");
            const mode = if (replacing) (try Dir.cwd().statFile(ctx.io, path, .{})).permissions else .default_file;
            try ctx.publish(path, saved, replacing, mode);
        }
        return .{ .json = try json(ctx.a, .{
            .path = name,
            .revision = try revision(ctx.a, saved),
            .model = try parse(ctx.a, encoded),
        }) };
    }

    fn lockWorkspace(ctx: Context) !Dir {
        const workspace = try Dir.openDirAbsolute(ctx.io, ctx.root, .{ .iterate = true });
        errdefer workspace.close(ctx.io);
        if (std.c.flock(workspace.handle, std.c.LOCK.EX | std.c.LOCK.NB) != 0) return error.WorkspaceBusy;
        return workspace;
    }

    fn publish(ctx: Context, path: []const u8, data: []const u8, overwrite: bool, mode: std.Io.File.Permissions) !void {
        var staged = try Dir.cwd().createFileAtomic(ctx.io, path, .{ .replace = overwrite, .permissions = mode });
        defer staged.deinit(ctx.io);
        try staged.file.writeStreamingAll(ctx.io, data);
        if (overwrite) try staged.replace(ctx.io) else try staged.link(ctx.io);
    }

    pub fn editor(ctx: *Context, id: []const u8, parameters: anytype) !Value {
        const session = try std.fmt.allocPrintSentinel(ctx.a, "/tmp/stick-man-live-{d}-{s}", .{ std.c.getuid(), id }, 0);
        const socket_path = try std.fmt.allocPrintSentinel(ctx.a, "{s}/editor.sock", .{session}, 0);
        if (!socketOwned(session, std.c.S.IFDIR, true) or !socketOwned(socket_path, std.c.S.IFSOCK, false))
            return error.LiveUnavailable;
        var request = (try json(ctx.a, parameters)).object;
        try request.put(ctx.a, "workspace", .{ .string = ctx.root });
        const payload = try std.json.Stringify.valueAlloc(ctx.a, Value{ .object = request }, .{});
        if (payload.len >= 256 * 1024) return ctx.fail("Live requests must fit in 256 KiB. Split the edits into smaller batches.");
        const socket = c.g_socket_new(c.G_SOCKET_FAMILY_UNIX, c.G_SOCKET_TYPE_STREAM, 0, null) orelse return error.LiveUnavailable;
        defer c.g_object_unref(socket);
        c.g_socket_set_timeout(socket, 5);
        const addr = c.g_unix_socket_address_new(socket_path.ptr) orelse return error.LiveUnavailable;
        defer c.g_object_unref(addr);
        if (c.g_socket_connect(socket, addr, null, null) == 0) return error.LiveUnavailable;
        const message = try std.mem.concat(ctx.a, u8, &.{ payload, "\n" });
        var sent: usize = 0;
        while (sent < message.len) {
            const n = c.g_socket_send(socket, message[sent..].ptr, message.len - sent, null, null);
            if (n <= 0) return error.LiveTimeout;
            sent += @intCast(n);
        }
        var received: std.ArrayList(u8) = .empty;
        var chunk: [8192]u8 = undefined;
        while (true) {
            const n = c.g_socket_receive(socket, &chunk, chunk.len, null, null);
            if (n < 0) return error.LiveTimeout;
            if (n == 0) break;
            if (received.items.len + @as(usize, @intCast(n)) > format.decoded_limit * 2) return error.LiveResponseTooLarge;
            try received.appendSlice(ctx.a, chunk[0..@intCast(n)]);
        }
        const result = try parse(ctx.a, received.items);
        const status = try requiredString(result, "status");
        if (std.mem.eql(u8, status, "unavailable")) return error.LiveUnavailable;
        if (std.mem.eql(u8, status, "conflict"))
            return ctx.fail("The shared model has changed. Inspect it again before editing.");
        if (std.mem.eql(u8, status, "invalid") or std.mem.eql(u8, status, "busy")) {
            const detail = try requiredString(result, "message");
            return ctx.fail(if (std.mem.eql(u8, detail, "SurfacePending")) "The editor is generating the surface. Retry when it finishes." else detail);
        }
        return result;
    }

    pub fn editorModel(ctx: Context, path: []const u8, response: Value) !Value {
        var obj = response.object;
        _ = obj.swapRemove("status");
        try obj.put(ctx.a, "path", .{ .string = path });
        if (string(obj.get("model"))) |encoded| {
            try obj.put(ctx.a, "model", try parse(ctx.a, encoded));
        }
        return .{ .object = obj };
    }

    fn listLive(ctx: *Context) !Result {
        const Model = struct {
            path: []const u8,
            resource_uri: []const u8,
            revision: []const u8,
            file_path: ?[]const u8,
            dirty: ?bool,
        };
        var models: std.ArrayList(Model) = .empty;
        const root = try Dir.openDirAbsolute(ctx.io, "/tmp", .{ .iterate = true });
        defer root.close(ctx.io);
        const prefix = try std.fmt.allocPrint(ctx.a, "stick-man-live-{d}-", .{std.c.getuid()});
        var it = root.iterate();
        while (try it.next(ctx.io)) |entry| {
            const id = sessionId(entry.name, prefix) orelse continue;
            const rs = ctx.editor(id, .{ .action = "inspect" }) catch {
                ctx.detail = null;
                continue;
            };
            try models.append(ctx.a, .{
                .path = try std.mem.concat(ctx.a, u8, &.{ live_prefix, id }),
                .resource_uri = try std.mem.concat(ctx.a, u8, &.{ resource_prefix, id }),
                .revision = try requiredString(rs, "revision"),
                .file_path = string(get(rs, "file_path")),
                .dirty = if (field(rs, "dirty") == .bool) field(rs, "dirty").bool else null,
            });
        }
        std.mem.sort(Model, models.items, {}, struct {
            fn less(_: void, a: Model, b: Model) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.less);
        return .{ .json = try json(ctx.a, .{ .models = models.items }) };
    }

    fn findObjects(ctx: *Context, name: []const u8, args: Value) !Result {
        const query = std.mem.trim(u8, try requiredString(args, "name"), " \t\r\n");
        if (query.len == 0) return ctx.fail("Supply part or all of an object or group name.");
        const folded_query = c.g_utf8_casefold(query.ptr, @intCast(query.len)) orelse return error.InvalidArgument;
        defer c.g_free(folded_query);
        const term = std.mem.span(folded_query);
        const source = try ctx.snapshot(name);
        var doc = try Document.decode(ctx.a, source.bytes);
        defer doc.deinit();
        const data = &doc.anim.data;
        const scene = &data.scene;
        const matches = struct {
            kind: []const u8,
            id: u32,
            name: []const u8,
            group_path: []const []const u8,
            pivot: [3]f32,
            keyframes: []u32,
        };
        var found: std.ArrayList(matches) = .empty;
        for (scene.items[0..scene.count]) |*group| {
            if (!nameContains(group.name.text(), term)) continue;
            var frames: std.ArrayList(u32) = .empty;
            for (scene.keys[0..scene.key_count]) |key| {
                if (key.group == group.id) try frames.append(ctx.a, key.frame);
            }
            try found.append(ctx.a, .{ .kind = "group", .id = group.id, .name = group.name.text(), .group_path = try groupPath(ctx.a, &doc, group.link.parent), .pivot = group.pivot, .keyframes = frames.items });
        }
        const roots = try doc.objectRoots(ctx.a);
        for (doc.pointSlice(), 0..) |point, i| {
            const label = doc.anim.object_names[i].text();
            if (!nameContains(label, term)) continue;
            var frames: std.ArrayList(u32) = .empty;
            for (data.tracks[0..data.track_count]) |*track| {
                const slot = doc.index(switch (track.kind) {
                    .bend => track.edge[0],
                    .position => track.point,
                    .weight => continue,
                }) orelse continue;
                if (roots[slot] != roots[i]) continue;
                for (track.keys(data)) |key| try frames.append(ctx.a, key.frame);
            }
            if (core.document.patches_api.find(&doc, point.id)) |patch| {
                for (patch.keys orelse &.{}) |key| try frames.append(ctx.a, key.frame);
            }
            std.mem.sort(u32, frames.items, {}, std.sort.asc(u32));
            var unique_count: usize = 0;
            for (frames.items) |frame| {
                if (unique_count > 0 and frames.items[unique_count - 1] == frame) continue;
                frames.items[unique_count] = frame;
                unique_count += 1;
            }
            try found.append(ctx.a, .{ .kind = "point", .id = point.id, .name = label, .group_path = try groupPath(ctx.a, &doc, scene.links[i].parent), .pivot = point.position, .keyframes = frames.items[0..unique_count] });
        }
        return .{ .json = try json(ctx.a, .{ .revision = source.revision, .objects = found.items }) };
    }

    const Snapshot = struct {
        bytes: []const u8,
        revision: []const u8,
        camera: viewport.View = .{},
        pose: ?f64 = null,
    };

    fn snapshot(ctx: *Context, path: []const u8) !Snapshot {
        if (sessionId(path, live_prefix)) |id| {
            const response = try ctx.editor(id, .{ .action = "inspect" });
            return .{
                .bytes = try requiredString(response, "model"),
                .revision = try requiredString(response, "revision"),
                .camera = if (get(response, "camera")) |v| try std.json.parseFromValueLeaky(viewport.View, ctx.a, v, .{}) else .{},
                .pose = if (get(response, "pose_frame")) |v| try std.json.parseFromValueLeaky(?f64, ctx.a, v, .{}) else null,
            };
        }
        const bytes = try readProject(ctx, try ctx.resolvedPath(path, null, false));
        return .{ .bytes = bytes, .revision = try revision(ctx.a, bytes) };
    }

    fn checkRevision(ctx: *Context, args: Value, current: []const u8) !void {
        if (get(args, "expected_revision") == null) return;
        if (!std.mem.eql(u8, try requiredRevision(args, "expected_revision"), current))
            return ctx.fail("The model changed. Read model_info and review the new revision.");
    }

    fn stats(ctx: *Context, path: []const u8, args: Value) !Result {
        const source = try ctx.snapshot(path);
        try ctx.checkRevision(args, source.revision);
        var doc = try Document.decode(ctx.a, source.bytes);
        defer doc.deinit();
        const operations = field(args, "operations");
        try ctx.doEdits(&doc, operations);
        const roots = try doc.objectRoots(ctx.a);
        var surface_keys: usize = 0;
        for (doc.patches) |patch| surface_keys += if (patch.keys) |keys| keys.len else 0;
        var objects: usize = 0;
        var low = @as([3]f32, @splat(std.math.inf(f32)));
        var high = @as([3]f32, @splat(-std.math.inf(f32)));
        for (doc.pointSlice(), roots) |point, root| {
            if (point.id == root) objects += 1;
            for (point.position, 0..) |v, i| {
                low[i] = @min(low[i], v);
                high[i] = @max(high[i], v);
            }
        }
        const data = &doc.anim.data;
        return .{ .json = try json(ctx.a, .{
            .path = path,
            .revision = source.revision,
            .proposed = operations != .null,
            .points = doc.point_count,
            .edges = doc.edge_count,
            .objects = objects,
            .groups = data.scene.count,
            .keys = data.used + data.scene.key_count + surface_keys,
            .point_bounds = if (doc.point_count == 0) null else .{ .min = low, .max = high },
        }) };
    }

    fn artifact(ctx: *Context, tool: Tool, name: []const u8, args: Value) !Result {
        const png = tool == .model_preview;
        const output = if (png and get(args, "output") == null) null else try requiredString(args, "output");
        const destination = if (output) |file| try ctx.resolvedPath(file, if (png) ".png" else ".glb", true) else null;
        const overwrite = try optionalBool(field(args, "overwrite"));
        if (overwrite and destination == null) return error.InvalidArgument;
        const source = try ctx.snapshot(name);
        try ctx.checkRevision(args, source.revision);
        var doc = try Document.decode(if (png) ctx.a else ctx.export_allocator, source.bytes);
        defer doc.deinit();
        if (!png) {
            const bytes = try core.exportGlb(ctx.export_allocator, doc);
            defer ctx.export_allocator.free(bytes);
            try ctx.publish(destination.?, bytes, overwrite, .default_file);
            return .{ .json = try json(ctx.a, .{ .path = output }) };
        }
        try ctx.doEdits(&doc, field(args, "operations"));
        const view = field(args, "view");
        const frame = field(args, "frame");
        const options: viewport.Preview = .{
            .camera = source.camera,
            .view = if (view == .null) .{} else try std.json.parseFromValueLeaky(viewport.View, ctx.a, view, .{}),
            .guides = try optionalBool(field(args, "guides")),
            .frame = if (frame == .null) source.pose else @as(f64, @floatFromInt(try frameValue(frame))),
        };
        var mesh = try core.generation.generate(ctx.a, .{ .document = doc });
        defer mesh.deinit(ctx.a);
        var buffer = std.Io.Writer.Allocating.init(ctx.a);
        try viewport.preview(ctx.a, .{ .memory = &buffer.writer }, &doc, mesh, options);
        const bytes = buffer.written();
        if (destination) |file| try ctx.publish(file, bytes, overwrite, .default_file);
        return .{ .image = .{ .path = output, .bytes = bytes, .revision = source.revision } };
    }

    pub fn call(ctx: *Context, tool: Tool, args: Value) !Result {
        if (tool == .sessions) return ctx.listLive();
        const path = try requiredString(args, "path");
        switch (tool) {
            .sessions, .model_wait, .modeling_guide => unreachable,
            .surface_sample => {
                const source = try ctx.snapshot(path);
                try ctx.checkRevision(args, source.revision);
                const doc = try Document.decode(ctx.a, source.bytes);
                defer doc.deinit();
                const point = try std.json.parseFromValueLeaky(u32, ctx.a, field(args, "point"), .{});
                const uv = try std.json.parseFromValueLeaky([2]f32, ctx.a, field(args, "uv"), .{});
                const time: ?f64 = if (get(args, "frame")) |v| @floatFromInt(try frameValue(v)) else null;
                const value = try core.document.patches_api.sampleAt(&doc, .{ .point = point, .uv = uv }, time);
                return .{ .json = try json(ctx.a, .{ .revision = source.revision, .sample = value }) };
            },
            .model_stats => return ctx.stats(path, args),
            .model_new => return ctx.fileTool(tool, path, args),
            .model_info, .model_edit => {
                const key = if (get(args, "mutation_id") != null) try requiredString(args, "mutation_id") else null;
                const id = sessionId(path, live_prefix) orelse {
                    if (key != null) return ctx.fail("mutation_id requires a live: model.");
                    return ctx.fileTool(tool, path, args);
                };
                const response = if (tool == .model_info)
                    try ctx.editor(id, .{ .action = "inspect" })
                else
                    try ctx.editor(id, .{ .action = "edit", .mutation_id = key, .revision = try requiredRevision(args, "expected_revision"), .named_operations = try wireEdits(ctx.a, field(args, "operations")) });
                return .{ .json = try ctx.editorModel(path, response) };
            },
            .objects => return ctx.findObjects(path, args),
            .model_preview, .model_export => return ctx.artifact(tool, path, args),
            else => {
                const id = sessionId(path, live_prefix) orelse return error.InvalidLiveId;
                if (tool == .timeline and std.mem.eql(u8, try requiredString(args, "action"), "inspect")) {
                    if (field(args, "frame") != .null) return error.InvalidArgument;
                    var response = try ctx.editor(id, .{ .action = "inspect" });
                    try ctx.checkRevision(args, try requiredString(response, "revision"));
                    _ = response.object.swapRemove("model");
                    return .{ .json = try ctx.editorModel(path, response) };
                }
                const expected = try requiredRevision(args, "expected_revision");
                const response = switch (tool) {
                    .set_viewport => try ctx.editor(id, .{ .action = "set_viewport", .revision = expected, .view = field(args, "view") }),
                    .timeline => blk: {
                        const action = try requiredString(args, "action");
                        const frame = field(args, "frame");
                        const transport: live.Transport = if (std.mem.eql(u8, action, "seek"))
                            .{ .seek = try frameValue(frame) }
                        else if (frame != .null)
                            return error.InvalidArgument
                        else if (std.mem.eql(u8, action, "play"))
                            .play
                        else if (std.mem.eql(u8, action, "pause"))
                            .pause
                        else if (std.mem.eql(u8, action, "rest"))
                            .rest
                        else if (std.mem.eql(u8, action, "stop"))
                            .stop
                        else
                            return error.InvalidArgument;
                        break :blk try ctx.editor(id, .{ .action = "set_timeline", .revision = expected, .transport = transport });
                    },
                    .selection_set => blk: {
                        const kind = try requiredString(args, "kind");
                        const target = field(args, "id");
                        const selection: live.Selection = if (std.mem.eql(u8, kind, "point"))
                            .{ .point = try frameValue(target) }
                        else if (std.mem.eql(u8, kind, "group"))
                            .{ .group = try frameValue(target) }
                        else if (std.mem.eql(u8, kind, "clear") and target == .null)
                            .clear
                        else
                            return error.InvalidArgument;
                        break :blk try ctx.editor(id, .{ .action = "select_object", .revision = expected, .selection = selection });
                    },
                    .project_new => try ctx.editor(id, .{ .action = "new_project", .revision = expected }),
                    .project_save => blk: {
                        const lock = try ctx.lockWorkspace();
                        defer lock.close(ctx.io);
                        break :blk try ctx.editor(id, .{ .action = "save_project", .revision = expected });
                    },
                    .project_save_as, .project_open => blk: {
                        const file = try requiredString(args, "file_path");
                        const save_as = tool == .project_save_as;
                        _ = try ctx.resolvedPath(file, null, save_as);
                        const lock = if (save_as) try ctx.lockWorkspace() else null;
                        defer if (lock) |handle| handle.close(ctx.io);
                        break :blk try ctx.editor(id, .{ .action = if (save_as) "save_project_as" else "open_project", .revision = expected, .file_path = file });
                    },
                    else => unreachable,
                };
                return .{ .json = try ctx.editorModel(path, response) };
            },
        }
    }
};

fn suffixMatches(path: []const u8, suffix: ?[]const u8) bool {
    return if (suffix) |ext| std.mem.endsWith(u8, path, ext) else format.isProject(path);
}

pub fn parse(a: Allocator, bytes: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, bytes, .{});
}

fn readProject(ctx: *const Context, path: []const u8) ![]const u8 {
    const limit: usize = if (format.compressedPath(path)) format.stored_limit else format.decoded_limit;
    if ((try Dir.cwd().statFile(ctx.io, path, .{})).kind != .file) return error.InvalidProjectPath;
    return Dir.cwd().readFileAlloc(ctx.io, path, ctx.a, .limited(limit));
}

fn socketOwned(path: [:0]const u8, expected_kind: u32, private_dir: bool) bool {
    const owner = std.c.getuid();
    const mode = if (builtin.os.tag == .linux) blk: {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &stat);
        if (rc != 0 or !stat.mask.TYPE or !stat.mask.MODE or !stat.mask.UID or stat.uid != owner) return false;
        break :blk stat.mode;
    } else blk: {
        var stat: std.c.Stat = undefined;
        if (std.c.fstatat(std.c.AT.FDCWD, path, &stat, std.c.AT.SYMLINK_NOFOLLOW) != 0 or stat.uid != owner) return false;
        break :blk stat.mode;
    };
    return (mode & std.c.S.IFMT) == expected_kind and (!private_dir or (mode & 0o777) == 0o700);
}

fn wireEdits(a: Allocator, operations: Value) ![]const Value {
    if (operations == .null) return &.{};
    if (operations != .array) return error.InvalidArgument;
    const batch = try a.alloc(Value, operations.array.items.len);
    for (batch, operations.array.items) |*entry, operation| {
        const op = try requiredString(operation, "op");
        var payload: std.json.ObjectMap = .{};
        var iter = operation.object.iterator();
        while (iter.next()) |item| {
            if (!std.mem.eql(u8, item.key_ptr.*, "op")) try payload.put(a, item.key_ptr.*, item.value_ptr.*);
        }
        if (std.mem.eql(u8, op, "add_point") and payload.get("size") == null) {
            try payload.put(a, "size", try json(a, [3]f32{ 0.4, 0.4, 0.4 }));
        }
        var envelope: std.json.ObjectMap = .{};
        try envelope.put(a, op, .{ .object = payload });
        entry.* = .{ .object = envelope };
    }
    return batch;
}

fn nameContains(label: []const u8, folded_query: []const u8) bool {
    if (label.len == 0) return false;
    const folded = c.g_utf8_casefold(label.ptr, @intCast(label.len)) orelse return false;
    defer c.g_free(folded);
    return std.mem.indexOf(u8, std.mem.span(folded), folded_query) != null;
}

fn groupPath(a: Allocator, doc: *const Document, parent: ?u32) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    const scene = &doc.anim.data.scene;
    var at = parent;
    while (at) |id| {
        const group = scene.get(id) orelse break;
        try parts.append(a, group.name.text());
        at = group.link.parent;
    }
    std.mem.reverse([]const u8, parts.items);
    return parts.items;
}
