//! File path helpers that behave like Go's path/filepath, which rd's output
//! naming was first written with.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Returns the extension of the last element of `path`, including the dot,
/// or "" if it has none.
pub fn ext(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0) {
        i -= 1;
        if (path[i] == '/') return "";
        if (path[i] == '.') return path[i..];
    }
    return "";
}

/// Joins a directory and a file name, leaving out a "." directory.
pub fn join(alloc: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    const d = std.mem.trimEnd(u8, dir, "/");
    if (std.mem.eql(u8, dir, ".") or std.mem.eql(u8, dir, "./")) return name;
    if (d.len == 0) return std.fmt.allocPrint(alloc, "/{s}", .{name});
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ d, name });
}

/// Returns everything but the last element of `path`, or "." if there's
/// nothing before it.
pub fn dirname(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
    if (slash == 0) return "/";
    return path[0..slash];
}

test ext {
    const testing = std.testing;
    try testing.expectEqualStrings(".mp4", ext("clip.mp4"));
    try testing.expectEqualStrings(".MP3", ext("dir.v2/100% Song.MP3"));
    try testing.expectEqualStrings("", ext("dir.v2/"));
    try testing.expectEqualStrings("", ext("~/Downloads"));
}

test join {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqualStrings("x.mp4", try join(alloc, ".", "x.mp4"));
    try testing.expectEqualStrings("out/x.mp4", try join(alloc, "out/", "x.mp4"));
    try testing.expectEqualStrings("/x.mp4", try join(alloc, "/", "x.mp4"));
}

test dirname {
    const testing = std.testing;
    try testing.expectEqualStrings(".", dirname("x.mp4"));
    try testing.expectEqualStrings("out/sub", dirname("out/sub/x.mp4"));
    try testing.expectEqualStrings("/", dirname("/x.mp4"));
}
