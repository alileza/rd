//! Running ffmpeg to merge separate video and audio streams, or to pull the
//! audio out of a video.
const std = @import("std");
const Io = std.Io;
const Env = @import("Env.zig");
const download = @import("download.zig");
const os = @import("os.zig");

pub const Input = struct {
    /// Names the stream in the progress line and the temporary file.
    label: []const u8,
    url: []const u8,
};

/// Downloads `inputs` next to `dest`, then has ffmpeg write `dest` from them
/// with `args` placed between the inputs and the output.
pub fn convert(
    env: Env,
    ffmpeg: []const u8,
    headers: []const std.http.Header,
    dest: []const u8,
    inputs: []const Input,
    args: []const []const u8,
) !void {
    var files: std.ArrayList([]const u8) = .empty;
    var slots: std.ArrayList(?usize) = .empty;
    defer {
        for (files.items) |f| Io.Dir.cwd().deleteFile(env.io, f) catch {};
        for (slots.items) |slot| os.keep(slot);
    }
    for (inputs) |in| {
        const file = try std.fmt.allocPrintSentinel(env.alloc, "{s}.{s}", .{ dest, in.label }, 0);
        try download.download(env, in.url, headers, file, in.label);
        try files.append(env.alloc, file);
        // The inputs are only needed until ffmpeg is done with them.
        try slots.append(env.alloc, os.deleteOnInterrupt(file));
    }
    try run(env, ffmpeg, files.items, args, dest);
}

/// Has ffmpeg write `dest` from the local `files`, via a .part file.
pub fn run(
    env: Env,
    ffmpeg: []const u8,
    files: []const []const u8,
    args: []const []const u8,
    dest: []const u8,
) !void {
    const part = try std.fmt.allocPrintSentinel(env.alloc, "{s}.part", .{dest}, 0);
    const slot = os.deleteOnInterrupt(part);
    defer os.keep(slot);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(env.alloc, &.{ ffmpeg, "-nostdin", "-loglevel", "error", "-y" });
    for (files) |f| try argv.appendSlice(env.alloc, &.{ "-i", f });
    try argv.appendSlice(env.alloc, args);
    try argv.append(env.alloc, part);

    const result = std.process.run(env.alloc, env.io, .{ .argv = argv.items }) catch |err|
        return env.fail("ffmpeg: {s}", .{@errorName(err)});
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        Io.Dir.cwd().deleteFile(env.io, part) catch {};
        // "-map 0:a:0" matches nothing when the input has no audio stream.
        if (std.mem.indexOf(u8, result.stderr, "matches no streams") != null) {
            return env.fail("this video has no audio track", .{});
        }
        env.log("{s}", .{result.stderr});
        return switch (result.term) {
            .exited => |code| env.fail("ffmpeg: exit status {d}", .{code}),
            else => env.fail("ffmpeg: {t}", .{result.term}),
        };
    }
    Io.Dir.cwd().rename(part, Io.Dir.cwd(), dest, env.io) catch |err|
        return env.fail("rename {s}: {s}", .{ part, @errorName(err) });
}

/// ffmpeg arguments that save the first audio stream as MP3 (VBR quality 2,
/// about 190 kbps) or M4A (the AAC stream as is).
pub fn audioArgs(format: []const u8) []const []const u8 {
    if (std.mem.eql(u8, format, "mp3")) {
        return &.{ "-map", "0:a:0", "-c:a", "libmp3lame", "-q:a", "2", "-f", "mp3" };
    }
    return &.{ "-map", "0:a:0", "-c:a", "copy", "-movflags", "+faststart", "-f", "ipod" };
}

/// ffmpeg arguments that merge a video-only and an audio-only input into an
/// MP4 without re-encoding.
pub const merge_args: []const []const u8 = &.{
    "-map", "0:v:0", "-map", "1:a:0", "-c", "copy", "-movflags", "+faststart", "-f", "mp4",
};

// Runs the real ffmpeg on generated clips: a clip with sound becomes an MP3,
// a silent clip gives "no audio track" and leaves no file behind.
test run {
    const testing = std.testing;
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const environ_path = testing.environ.getPosix("PATH") orelse return error.SkipZigTest;
    const ffmpeg = try os.lookPath(alloc, io, environ_path, "ffmpeg") orelse return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);

    const clip = struct {
        fn make(a: std.mem.Allocator, ff: []const u8, path: []const u8, sound: bool) !void {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, &.{ ff, "-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc=duration=1:size=160x120:rate=10" });
            if (sound) try argv.appendSlice(a, &.{ "-f", "lavfi", "-i", "sine=frequency=440:duration=1", "-shortest" });
            try argv.appendSlice(a, &.{ "-c:v", "libx264", "-pix_fmt", "yuv420p", path });
            const r = try std.process.run(a, testing.io, .{ .argv = argv.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    };
    const sound = try std.fs.path.join(alloc, &.{ dir, "sound.mp4" });
    const silent = try std.fs.path.join(alloc, &.{ dir, "silent.mp4" });
    try clip.make(alloc, ffmpeg, sound, true);
    try clip.make(alloc, ffmpeg, silent, false);

    var diag: @import("Diag.zig") = .{};
    var discard: Io.Writer.Discarding = .init(&.{});
    const env: Env = .{
        .alloc = alloc,
        .io = io,
        .client = undefined,
        .diag = &diag,
        .path = "",
        .stdout = &discard.writer,
        .stderr = &discard.writer,
    };

    const mp3 = try std.fs.path.join(alloc, &.{ dir, "a.mp3" });
    try run(env, ffmpeg, &.{sound}, audioArgs("mp3"), mp3);
    const st = try Io.Dir.cwd().statFile(io, mp3, .{});
    try testing.expect(st.size > 0);

    const none = try std.fs.path.join(alloc, &.{ dir, "b.mp3" });
    try testing.expectError(error.Reported, run(env, ffmpeg, &.{silent}, audioArgs("mp3"), none));
    try testing.expectEqualStrings("this video has no audio track", diag.msg);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, none, .{}));
    const part = try std.fmt.allocPrint(alloc, "{s}.part", .{none});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, part, .{}));
}
