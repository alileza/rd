//! Diag carries the message of the last error rd can explain. Zig errors are
//! bare names, so a function that knows why it failed writes the reason here
//! and returns error.Reported; main prints it.
const Diag = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

msg: []const u8 = "",

pub const Error = error{Reported};

/// Records the formatted message and returns error.Reported for the caller
/// to return.
pub fn fail(
    self: *Diag,
    alloc: Allocator,
    comptime fmt: []const u8,
    args: anytype,
) Error {
    self.msg = std.fmt.allocPrint(alloc, fmt, args) catch "out of memory";
    return error.Reported;
}

/// Prefixes the recorded message, like Go's fmt.Errorf("%s: %w").
pub fn wrap(self: *Diag, alloc: Allocator, prefix: []const u8) void {
    self.msg = std.fmt.allocPrint(alloc, "{s}: {s}", .{ prefix, self.msg }) catch self.msg;
}

test fail {
    const testing = std.testing;
    var diag: Diag = .{};
    const err = diag.fail(testing.allocator, "no {s} here", .{"video"});
    defer testing.allocator.free(diag.msg);
    try testing.expectEqual(error.Reported, err);
    try testing.expectEqualStrings("no video here", diag.msg);
}
