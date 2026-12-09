const std = @import("std");
const document = @import("core").document;
const Document = document.Document;
const Vec3 = document.Vec3;
const atomicWrite = @import("ui.zig").atomicWrite;

const Edit = union(enum) {
    add_point: struct { position: Vec3, size: Vec3 },
    update_point: struct { id: u32, position: ?Vec3 = null, size: ?Vec3 = null, negative: ?bool = null },
    delete_point: struct { id: u32 },
    connect: struct { endpoints: [2]u32 },
    split_branch: struct { endpoints: [2]u32 },
    update_branch: struct {
        endpoints: [2]u32,
        scale: ?[2]f32 = null,
        negative: ?bool = null,
    },
    disconnect: struct { endpoints: [2]u32 },
    set_object_color: struct { id: u32, rgb: Vec3 },
    set_surface: struct {
        mode: ?document.Mode = null,
        symmetry: ?bool = null,
        blend: ?f32 = null,
        cell_size: ?f32 = null,
        refine: ?bool = null,
    },

    fn apply(edit: Edit, doc: *Document) !void {
        switch (edit) {
            .add_point => |op| {
                const id = try doc.add(op.position, op.size[1] / 2);
                try doc.dimensions(id, op.size);
            },
            .update_point => |op| {
                if (doc.index(op.id) == null) return error.InvalidSelection;
                if (op.position) |value| try doc.move(op.id, value);
                if (op.size) |value| try doc.dimensions(op.id, value);
                if (op.negative) |value| try doc.setNegative(op.id, value, false);
            },
            .delete_point => |op| try doc.delete(op.id),
            .connect => |op| try doc.connect(op.endpoints[0], op.endpoints[1]),
            .split_branch => |op| _ = try doc.splitBranch(try branchIndex(doc, op.endpoints)),
            .update_branch => |op| {
                const edge = try branchIndex(doc, op.endpoints);
                if (op.scale) |scale| try doc.branchScale(edge, scale[0], scale[1]);
                if (op.negative) |value| try doc.branchNegative(edge, value);
            },
            .disconnect => |op| {
                const edge = try branchIndex(doc, op.endpoints);
                doc.edge_count -= 1;
                @memmove(doc.edges[edge..doc.edge_count], doc.edges[edge + 1 .. doc.edge_count + 1]);
            },
            .set_object_color => |op| try doc.setObjectColor(op.id, op.rgb),
            .set_surface => |op| {
                if (op.mode) |value| doc.generation.mode = value;
                if (op.symmetry) |value| doc.symmetry = value;
                if (op.blend) |value| doc.generation.blend = value;
                if (op.cell_size) |value| doc.generation.cell_size = value;
                if (op.refine) |value| doc.generation.refine = value;
            },
        }
        try doc.validate();
    }
};

fn branchIndex(doc: *const Document, endpoints: [2]u32) !usize {
    const a, const b = endpoints;
    for (doc.edgeSlice(), 0..) |edge, i| {
        if ((edge.a == a and edge.b == b) or (edge.a == b and edge.b == a)) return i;
    }
    return error.InvalidEdge;
}

pub fn applyEdits(a: std.mem.Allocator, io: std.Io, source: []const u8, edits: []const u8, output: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var doc: Document = .{ .symmetry = false };
    if (!std.mem.eql(u8, source, "-")) {
        const bytes = try cwd.readFileAlloc(io, source, a, .limited(1024 * 1024));
        defer a.free(bytes);
        doc = try Document.decode(a, bytes);
    }

    const request = try cwd.readFileAlloc(io, edits, a, .limited(1024 * 1024));
    defer a.free(request);
    const parsed = try std.json.parseFromSlice([]Edit, a, request, .{});
    defer parsed.deinit();
    for (parsed.value, 1..) |edit, i| edit.apply(&doc) catch |err| {
        std.debug.print("Edit {d} ({s}): {s}\n", .{ i, @tagName(edit), @errorName(err) });
        return error.InvalidEdit;
    };

    const bytes = try doc.encode(a);
    defer a.free(bytes);
    try atomicWrite(a, io, output, bytes);
}
