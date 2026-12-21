//! Each editor holds a separate lock for the lifetime of its recovery slot.
//! The document itself is atomically replaced, so its inode cannot be the lock.
const std = @import("std");
const ui = @import("ui.zig");
const core = @import("core");
const Dir = std.Io.Dir;

pub const Slot = struct {
    path: []u8,
    lock_path: []u8,
    lock: std.Io.File,
    recovered: bool = false,

    pub fn clear(self: *Slot) void {
        Dir.cwd().deleteFile(ui.app.io, self.path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => ui.report(err),
        };
    }
    pub fn close(self: Slot) void {
        const app = ui.app;
        Dir.cwd().deleteFile(app.io, self.lock_path) catch {};
        self.lock.close(app.io);
        app.a.free(self.lock_path);
        app.a.free(self.path);
    }
    fn acquire(base: []const u8, name: []const u8) !Slot {
        const app = ui.app;
        const path = try std.fs.path.join(app.a, &.{ base, name });
        errdefer app.a.free(path);
        const marker = try std.fmt.allocPrint(app.a, "{s}.lock", .{path});
        errdefer app.a.free(marker);
        const lock = try Dir.cwd().createFile(app.io, marker, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
        return .{ .path = path, .lock_path = marker, .lock = lock };
    }
    pub fn init(config: []const u8) !Slot {
        const app = ui.app;
        const base = try std.fs.path.join(app.a, &.{ config, "stick-man", "recovery" });
        defer app.a.free(base);
        _ = try Dir.cwd().createDirPathStatus(app.io, base, .fromMode(0o700));
        const dir = try Dir.cwd().openDir(app.io, base, .{ .iterate = true });
        defer dir.close(app.io);
        var it = dir.iterate();
        while (try it.next(app.io)) |entry| {
            if (entry.kind != .file or !core.document.format.isProject(entry.name)) continue;
            var slot = acquire(base, entry.name) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
            const bytes = dir.readFileAlloc(app.io, entry.name, app.a, .limited(core.document.file_limit)) catch {
                slot.close();
                continue;
            };
            defer app.a.free(bytes);
            const doc = core.document.Document.decode(app.a, bytes) catch |err| {
                std.log.warn("Preserving unreadable recovery file {s}: {s}", .{ slot.path, @errorName(err) });
                slot.close();
                continue;
            };
            app.doc.replace(doc);
            app.selected = if (doc.point_count > 0) doc.points[0].id else null;
            slot.recovered = true;
            return slot;
        }
        var nonce: u128 = undefined;
        app.io.random(std.mem.asBytes(&nonce));
        var buf: [64]u8 = undefined;
        return acquire(base, try std.fmt.bufPrint(&buf, "{x}.stick", .{nonce}));
    }
};

pub fn checkpoint() void {
    const app = ui.app;
    const slot = app.recovery orelse return;
    const bytes = app.doc.encode(app.a) catch |err| return ui.report(err);
    defer app.a.free(bytes);
    if (app.saved) |saved| if (std.mem.eql(u8, saved, bytes)) return clear();
    // Finish a recovered legacy slot in its original format until saved.
    const compressed = if (core.document.format.compressedPath(slot.path)) core.document.format.pack(app.a, bytes) catch |err| return ui.report(err) else null;
    defer if (compressed) |buf| app.a.free(buf);
    ui.atomicWrite(app.a, app.io, slot.path, compressed orelse bytes) catch |err| ui.report(err);
}
pub fn clear() void {
    if (ui.app.recovery) |*slot| slot.clear();
}
