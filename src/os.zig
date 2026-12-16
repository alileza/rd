//! Operating system helpers: finding programs on PATH and cleaning up
//! partial files when the user presses Ctrl-C.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Returns the path of the executable `name` in the directories of `path`
/// (a PATH value), like Go's exec.LookPath, or null if there is none.
pub fn lookPath(alloc: Allocator, io: Io, path: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const full = try std.fs.path.join(alloc, &.{ if (dir.len == 0) "." else dir, name });
        const stat = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        if (stat.kind != .file) continue;
        Io.Dir.cwd().access(io, full, .{ .execute = true }) catch continue;
        return full;
    }
    return null;
}

/// Paths of partial and temporary files to delete if rd is interrupted. A
/// slot holds a path only while its file must not outlive rd. rd has at most
/// five at once: two downloaded streams, their .part files and ffmpeg's.
var partial_files: [8]std.atomic.Value(?[*:0]const u8) = @splat(.init(null));

/// Deletes `path` if rd is interrupted before `keep` is called with the
/// returned slot. Paths beyond the few rd ever has at once are not tracked.
pub fn deleteOnInterrupt(path: [:0]const u8) ?usize {
    for (&partial_files, 0..) |*slot, i| {
        if (slot.cmpxchgStrong(null, path.ptr, .seq_cst, .seq_cst) == null) return i;
    }
    return null;
}

/// Stops tracking a file registered with deleteOnInterrupt.
pub fn keep(slot: ?usize) void {
    if (slot) |i| partial_files[i].store(null, .seq_cst);
}

/// Makes Ctrl-C delete the partial files and exit with status 130, so an
/// interrupted download never leaves a .part file behind.
pub fn handleInterrupt() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onInterrupt },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
}

fn onInterrupt(_: std.posix.SIG) callconv(.c) void {
    for (&partial_files) |*slot| {
        if (slot.load(.seq_cst)) |path| unlink(path);
    }
    exit(130);
}

fn unlink(path: [*:0]const u8) void {
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.unlinkat(std.os.linux.AT.FDCWD, path, 0),
        else => _ = std.c.unlink(path),
    }
}

fn exit(status: u8) noreturn {
    switch (builtin.os.tag) {
        .linux => std.os.linux.exit_group(status),
        else => std.c._exit(status),
    }
}

test lookPath {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const io = testing.io;
    try testing.expectEqualStrings("/bin/sh", (try lookPath(arena.allocator(), io, "/nonexistent:/bin", "sh")).?);
    try testing.expectEqual(null, try lookPath(arena.allocator(), io, "/bin", "no-such-program-rd"));
}

test deleteOnInterrupt {
    const testing = std.testing;
    const a = deleteOnInterrupt("a.part");
    const b = deleteOnInterrupt("b.part");
    try testing.expect(a != null and b != null and a.? != b.?);
    keep(a);
    keep(b);
    try testing.expectEqual(null, partial_files[a.?].load(.seq_cst));
}
