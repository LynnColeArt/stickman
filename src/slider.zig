//! A native GTK scale with an editable readout in model units.
const std = @import("std");
const c = @import("c.zig").api;

pub const Property = enum {
    x,
    y,
    z,
    width,
    height,
    depth,
    point_blend,
    branch_width,
    branch_depth,
    branch_blend,
    cell_size,
    blend,

    pub fn isPosition(self: Property) bool {
        return @intFromEnum(self) <= @intFromEnum(Property.z);
    }
    fn limits(self: Property) [3]f64 {
        return switch (self) {
            .x, .y, .z => .{ -100, 100, 0.01 },
            .width, .height, .depth => .{ 0.04, 6, 0.01 },
            .branch_width, .branch_depth => .{ 10, 300, 1 },
            .cell_size => .{ 0.005, 0.5, 0.005 },
            else => .{ 0, 0.5, 0.001 },
        };
    }
};

pub const Slider = struct {
    property: Property,
    scale: ?*c.GtkWidget,
    entry: ?*c.GtkWidget,
    caption: ?*c.GtkWidget,
    value: ?f64 = null,
    center: f64 = 0,
    syncing: bool = false,
    edit: *const fn (Property, f64) void,
    invalid: *const fn ([*:0]const u8) void,

    pub fn init(self: *Slider, property: Property, name: [*:0]const u8, grid: ?*c.GtkWidget, row: c_int, edit: *const fn (Property, f64) void, invalid: *const fn ([*:0]const u8) void) void {
        const limits = property.limits();
        self.* = .{
            .property = property,
            .edit = edit,
            .invalid = invalid,
            .scale = c.gtk_scale_new_with_range(c.GTK_ORIENTATION_HORIZONTAL, limits[0], limits[1], limits[2]),
            .entry = c.gtk_entry_new(),
            .caption = c.gtk_label_new(name),
        };
        if (property.isPosition()) c.gtk_range_set_range(self.scale, -2, 2);
        c.gtk_label_set_xalign(self.caption, 0);
        c.gtk_label_set_mnemonic_widget(self.caption, self.scale);
        c.gtk_scale_set_draw_value(self.scale, 0);
        c.gtk_range_set_round_digits(self.scale, 3);
        c.gtk_widget_set_hexpand(self.scale, 1);
        c.gtk_widget_set_size_request(self.scale, 92, -1);
        c.gtk_entry_set_width_chars(self.entry, 7);
        c.gtk_entry_set_max_width_chars(self.entry, 7);
        c.gtk_entry_set_alignment(self.entry, 1);
        c.gtk_widget_set_tooltip_text(self.entry, "Type an exact value. Enter applies it and Esc restores it.");
        c.gtk_grid_attach(grid, self.caption, 0, row, 1, 1);
        c.gtk_grid_attach(grid, self.scale, 1, row, 1, 1);
        c.gtk_grid_attach(grid, self.entry, 2, row, 1, 1);
        self.connect(self.scale, "value-changed", &changed);
        self.connect(self.entry, "activate", &activate);
        self.connect(self.entry, "focus-out-event", &blur);
        self.connect(self.entry, "key-press-event", &key);
    }

    fn connect(self: *Slider, widget: ?*c.GtkWidget, signal: [*:0]const u8, callback: anytype) void {
        _ = c.g_signal_connect_data(widget, signal, @ptrCast(callback), self, null, 0);
    }

    pub fn display(self: *Slider, value: ?f64, enabled: bool, dragging: bool) void {
        self.syncing = true;
        defer self.syncing = false;
        const previous = self.value;
        self.value = value;
        if (value) |v| {
            // Keep normal-sized models easy to adjust while admitting full world coordinates in the entry.
            if (self.property.isPosition() and !dragging and @abs(v - self.center) >= 1.95) {
                self.center = std.math.clamp(v, -98, 98);
                c.gtk_range_set_range(self.scale, self.center - 2, self.center + 2);
            }
            c.gtk_range_set_value(self.scale, v);
        }
        if (previous != value or value == null) self.restore();
        for ([_]?*c.GtkWidget{ self.scale, self.entry, self.caption }) |w| c.gtk_widget_set_sensitive(w, @intFromBool(enabled));
    }

    fn formatted(self: *Slider, buf: *[48]u8) [:0]const u8 {
        const v = self.value orelse return "—";
        return switch (self.property) {
            .branch_width, .branch_depth => std.fmt.bufPrintZ(buf, "{d:.1}", .{v}) catch unreachable,
            else => std.fmt.bufPrintZ(buf, "{d:.3}", .{v}) catch unreachable,
        };
    }
    fn restore(self: *Slider) void {
        var buf: [48]u8 = undefined;
        c.gtk_entry_set_text(self.entry, self.formatted(&buf));
    }
    fn changed(_: ?*c.GtkWidget, self: *Slider) callconv(.c) void {
        const v = c.gtk_range_get_value(self.scale);
        if (!self.syncing and self.value != v) self.edit(self.property, v);
    }
    fn activate(_: ?*c.GtkWidget, self: *Slider) callconv(.c) void {
        self.applyEntry();
    }
    pub fn applyEntry(self: *Slider) void {
        if (self.syncing or self.value == null) return;
        var buf: [48]u8 = undefined;
        const input = std.mem.trim(u8, std.mem.span(c.gtk_entry_get_text(self.entry)), " \t");
        if (std.mem.eql(u8, input, self.formatted(&buf))) return;
        const v = std.fmt.parseFloat(f64, input) catch std.math.nan(f64);
        const limits = self.property.limits();
        if (std.math.isFinite(v) and v >= limits[0] and v <= limits[1]) {
            self.edit(self.property, v);
        } else {
            self.invalid(std.fmt.bufPrintZ(&buf, "Enter a value from {d} to {d}.", .{ limits[0], limits[1] }) catch unreachable);
        }
        self.restore();
    }
    fn blur(widget: ?*c.GtkWidget, _: ?*c.GdkEvent, self: *Slider) callconv(.c) c.gboolean {
        activate(widget, self);
        return 0;
    }
    fn key(_: ?*c.GtkWidget, event: *c.GdkEventKey, self: *Slider) callconv(.c) c.gboolean {
        if (event.keyval != c.GDK_KEY_Escape) return 0;
        self.restore();
        return 1;
    }
};
