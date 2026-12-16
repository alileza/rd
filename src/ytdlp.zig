//! Handing media rd can't reach itself to yt-dlp.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Env = @import("Env.zig");
const Media = @import("Media.zig");
const os = @import("os.zig");
const paths = @import("paths.zig");

pub const Options = struct {
    /// The link the user gave.
    url: []const u8,
    dest: []const u8,
    /// mp4, mp3 or m4a.
    format: []const u8,
    ffmpeg: bool,
    print_url: bool,
};

/// Has yt-dlp download `m`, which rd can't reach itself, or print its media
/// URLs.
pub fn handOff(env: Env, m: Media, opts: Options) !void {
    const ytdlp = try os.lookPath(env.alloc, env.io, env.path, "yt-dlp") orelse {
        return env.fail("{s}: {s}; install yt-dlp (https://github.com/yt-dlp/yt-dlp) and rd will hand it such videos", .{
            m.site,
            m.unreachable_reason.?,
        });
    };
    const a = try args(env.alloc, opts);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(env.alloc, ytdlp);
    try argv.appendSlice(env.alloc, a.args);

    if (!opts.print_url) {
        if (m.title.len > 0) {
            env.log("{s} {s}: {s}\n", .{ m.site, m.id, m.title });
        } else {
            env.log("{s} {s}\n", .{ m.site, m.id });
        }
        env.log("  {s}, so yt-dlp downloads it\n", .{m.unreachable_reason.?});
    }
    try env.stdout.flush();

    // yt-dlp writes its progress to stdout; rd's stdout is the saved path.
    var child = std.process.spawn(env.io, .{
        .argv = argv.items,
        .stdout = if (opts.print_url) .inherit else .{ .file = std.Io.File.stderr() },
    }) catch |err| return env.fail("yt-dlp: {s}", .{@errorName(err)});
    const term = child.wait(env.io) catch |err| return env.fail("yt-dlp: {s}", .{@errorName(err)});
    switch (term) {
        .exited => |code| if (code != 0) return env.fail("yt-dlp: exit status {d}", .{code}),
        else => return env.fail("yt-dlp: {t}", .{term}),
    }
    if (!opts.print_url) try env.stdout.print("{s}\n", .{a.final});
}

const Args = struct {
    /// The path yt-dlp saves to: dest with a lower-case extension.
    final: []const u8,
    args: []const []const u8,
};

/// Returns the yt-dlp arguments that save the link the way rd would:
/// H.264 + AAC video, or MP3 or M4A audio. With print_url, yt-dlp prints the
/// media URL(s) instead, like rd -url.
fn args(alloc: Allocator, opts: Options) Allocator.Error!Args {
    var a: std.ArrayList([]const u8) = .empty;
    try a.append(alloc, "--no-playlist");
    if (std.mem.eql(u8, opts.format, "mp3")) {
        try a.appendSlice(alloc, &.{ "-f", "ba[acodec^=mp4a]/ba", "-x", "--audio-format", "mp3", "--audio-quality", "2" });
    } else if (std.mem.eql(u8, opts.format, "m4a")) {
        try a.appendSlice(alloc, &.{ "-f", "ba[acodec^=mp4a]", "-x", "--audio-format", "m4a" });
    } else if (opts.ffmpeg) {
        try a.appendSlice(alloc, &.{ "-f", "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4]", "--merge-output-format", "mp4" });
    } else {
        // Merging separate streams needs ffmpeg.
        try a.appendSlice(alloc, &.{ "-f", "b[ext=mp4]" });
    }

    const base = opts.dest[0 .. opts.dest.len - paths.ext(opts.dest).len];
    const final = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ base, opts.format });
    if (opts.print_url) {
        try a.append(alloc, "--get-url");
    } else {
        // -o is a template: escape % and let yt-dlp fill in the extension,
        // which changes as it merges or converts.
        const escaped = try std.mem.replaceOwned(u8, alloc, base, "%", "%%");
        try a.appendSlice(alloc, &.{ "--quiet", "--progress", "-o", try std.fmt.allocPrint(alloc, "{s}.%(ext)s", .{escaped}) });
    }
    try a.appendSlice(alloc, &.{ "--", opts.url });
    return .{ .final = final, .args = a.items };
}

test args {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const u = "https://www.youtube.com/watch?v=6oGTp_HJxfc";

    const Case = struct {
        name: []const u8,
        dest: []const u8,
        format: []const u8,
        ffmpeg: bool,
        print_url: bool,
        final: []const u8,
        want: []const []const u8,
    };
    const cases = [_]Case{
        .{ .name = "video", .dest = "out/youtube-x.mp4", .format = "mp4", .ffmpeg = true, .print_url = false, .final = "out/youtube-x.mp4", .want = &.{
            "--no-playlist", "-f",         "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4]", "--merge-output-format", "mp4",
            "--quiet",       "--progress", "-o",                                            "out/youtube-x.%(ext)s", "--",
            u,
        } },
        .{ .name = "video without ffmpeg", .dest = "clip.mp4", .format = "mp4", .ffmpeg = false, .print_url = false, .final = "clip.mp4", .want = &.{
            "--no-playlist", "-f", "b[ext=mp4]", "--quiet", "--progress", "-o", "clip.%(ext)s", "--", u,
        } },
        .{ .name = "mp3, upper-case extension, % in name", .dest = "100% Song.MP3", .format = "mp3", .ffmpeg = true, .print_url = false, .final = "100% Song.mp3", .want = &.{
            "--no-playlist", "-f",         "ba[acodec^=mp4a]/ba", "-x",                 "--audio-format", "mp3", "--audio-quality", "2",
            "--quiet",       "--progress", "-o",                  "100%% Song.%(ext)s", "--",             u,
        } },
        .{ .name = "m4a", .dest = "song.m4a", .format = "m4a", .ffmpeg = true, .print_url = false, .final = "song.m4a", .want = &.{
            "--no-playlist", "-f",         "ba[acodec^=mp4a]", "-x",           "--audio-format", "m4a",
            "--quiet",       "--progress", "-o",               "song.%(ext)s", "--",             u,
        } },
        .{ .name = "print URLs", .dest = "youtube-x.mp4", .format = "mp4", .ffmpeg = true, .print_url = true, .final = "youtube-x.mp4", .want = &.{
            "--no-playlist", "-f", "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4]", "--merge-output-format", "mp4",
            "--get-url",     "--", u,
        } },
    };
    for (cases) |c| {
        const got = try args(alloc, .{ .url = u, .dest = c.dest, .format = c.format, .ffmpeg = c.ffmpeg, .print_url = c.print_url });
        testing.expectEqualStrings(c.final, got.final) catch |err| {
            std.debug.print("case: {s}\n", .{c.name});
            return err;
        };
        try testing.expectEqual(c.want.len, got.args.len);
        for (c.want, got.args) |w, g| try testing.expectEqualStrings(w, g);
    }
}
