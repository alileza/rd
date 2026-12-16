//! Env is what rd's commands run with: memory, I/O, the HTTP client and the
//! standard streams.
const Env = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Client = @import("Client.zig");
const Diag = @import("Diag.zig");

/// An arena: rd is a short-lived command and frees everything on exit.
alloc: Allocator,
io: std.Io,
client: *Client,
diag: *Diag,
/// The PATH to look up ffmpeg and yt-dlp in.
path: []const u8,
/// Where the saved file's path, or the media URLs, go.
stdout: *std.Io.Writer,
/// Where progress and messages go.
stderr: *std.Io.Writer,

/// Prints to stderr and flushes, so progress shows up as it happens.
pub fn log(self: Env, comptime fmt: []const u8, args: anytype) void {
    self.stderr.print(fmt, args) catch {};
    self.stderr.flush() catch {};
}

/// Records why rd failed; see Diag.fail.
pub fn fail(self: Env, comptime fmt: []const u8, args: anytype) Diag.Error {
    return self.diag.fail(self.alloc, fmt, args);
}
