//! rd downloads a video, reel or short from a share URL into the current
//! directory, or just its audio with -audio.
//!
//!     rd https://www.facebook.com/share/r/<code>/
//!     rd -o ~/Downloads https://www.youtube.com/shorts/<id>
const std = @import("std");
const build_options = @import("build_options");
const Io = std.Io;
const cli = @import("cli.zig");
const download = @import("download.zig");
const extractor = @import("extractor.zig");
const ffmpeg = @import("ffmpeg.zig");
const os = @import("os.zig");
const paths = @import("paths.zig");
const ytdlp = @import("ytdlp.zig");
const Client = @import("Client.zig");
const Diag = @import("Diag.zig");
const Env = @import("Env.zig");
const Url = @import("Url.zig");

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &stdout_buf);
    var stderr_buf: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buf);
    defer stdout.interface.flush() catch {};

    const argv = try init.minimal.args.toSlice(alloc);
    var msg_buf: [512]u8 = undefined;
    const args = switch (cli.parse(argv[1..], &msg_buf)) {
        .args => |a| a,
        .help => {
            stderr.interface.writeAll(cli.usage) catch {};
            stderr.interface.flush() catch {};
            return;
        },
        .invalid => |msg| {
            stderr.interface.print("{s}\n{s}", .{ msg, cli.usage }) catch {};
            stderr.interface.flush() catch {};
            std.process.exit(2);
        },
    };
    if (args.version) {
        try stdout.interface.print("rd {s}\n", .{build_options.version});
        return;
    }
    if (args.positional.len != 1) {
        stderr.interface.writeAll(cli.usage) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(2);
    }

    os.handleInterrupt();
    var diag: Diag = .{};
    var client: Client = .init(alloc, io, &diag);
    defer client.deinit();
    const env: Env = .{
        .alloc = alloc,
        .io = io,
        .client = &client,
        .diag = &diag,
        .path = init.environ_map.get("PATH") orelse "",
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
    };

    run(env, args.positional[0], args.out, args.audio, args.url) catch |err| {
        stdout.interface.flush() catch {};
        const msg = if (err == error.Reported) diag.msg else @errorName(err);
        env.log("rd: {s}\n", .{msg});
        std.process.exit(1);
    };
}

fn run(env: Env, raw_url: []const u8, out: []const u8, audio_only: bool, print_url: bool) !void {
    // -o names a file when it has an extension and isn't an existing
    // directory. The file's extension picks the format.
    var format: []const u8 = if (audio_only) "mp3" else "mp4";
    var to_file = false;
    const out_is_dir = if (Io.Dir.cwd().statFile(env.io, out, .{})) |st| st.kind == .directory else |_| false;
    if (!out_is_dir and paths.ext(out).len > 0) {
        to_file = true;
        const ext = try std.ascii.allocLowerString(env.alloc, paths.ext(out)[1..]);
        if (std.mem.eql(u8, ext, "mp3") or std.mem.eql(u8, ext, "m4a")) {
            format = ext;
        } else if (std.mem.eql(u8, ext, "mp4") and audio_only) {
            return env.fail("-audio can't save to {s}: use .mp3 or .m4a", .{out});
        } else if (!std.mem.eql(u8, ext, "mp4")) {
            return env.fail("can't save to {s}: use .mp4 for video, or .mp3 or .m4a for audio", .{out});
        }
    }
    const audio = !std.mem.eql(u8, format, "mp4");

    const ffmpeg_path = try os.lookPath(env.alloc, env.io, env.path, "ffmpeg");
    if (audio and ffmpeg_path == null and !print_url) {
        return env.fail("saving {s} needs ffmpeg; install it and retry", .{
            try std.ascii.allocUpperString(env.alloc, format),
        });
    }

    const url = Url.parse(env.alloc, raw_url) catch return env.fail("parse url: invalid URL {s}", .{raw_url});
    const site = extractor.find(url) orelse return env.fail("unsupported URL: {s}", .{url.host});
    const ctx: extractor.Ctx = .{ .alloc = env.alloc, .client = env.client, .diag = env.diag };
    const m = site.extract(ctx, url) catch |err| {
        if (err == error.Reported) {
            env.diag.wrap(env.alloc, site.name);
            return err;
        }
        return env.fail("{s}: {s}", .{ site.name, @errorName(err) });
    };

    const dest = if (to_file) out else try paths.join(env.alloc, out, try m.filename(env.alloc, format));

    if (m.unreachable_reason != null) {
        return ytdlp.handOff(env, m, .{
            .url = raw_url,
            .dest = dest,
            .format = format,
            .ffmpeg = ffmpeg_path != null,
            .print_url = print_url,
        });
    }

    if (audio and m.no_audio and !print_url) {
        return env.fail("this {s} video has no audio track", .{m.site});
    }

    // For video, prefer the split streams when ffmpeg can mux them, else the
    // single file.
    const split = !audio and m.video_url != null and (ffmpeg_path != null or m.url == null);
    if (split and ffmpeg_path == null and !print_url) {
        return env.fail("{s} only serves this video as separate video and audio streams; install ffmpeg to merge them", .{m.site});
    }

    if (print_url) {
        if (audio and m.audio_url != null) {
            try env.stdout.print("{s}\n", .{m.audio_url.?});
        } else if (split) {
            try env.stdout.print("{s}\n{s}\n", .{ m.video_url.?, m.audio_url.? });
        } else {
            try env.stdout.print("{s}\n", .{m.url orelse ""});
        }
        return;
    }

    Io.Dir.cwd().createDirPath(env.io, paths.dirname(dest)) catch |err|
        return env.fail("mkdir {s}: {s}", .{ paths.dirname(dest), @errorName(err) });

    const quality = if (audio) format else if (split) m.video_quality else m.quality;
    if (m.title.len > 0) {
        env.log("{s} {s} ({s}): {s}\n", .{ m.site, m.id, quality, m.title });
    } else {
        env.log("{s} {s} ({s})\n", .{ m.site, m.id, quality });
    }
    if (m.note) |note| if (!audio) env.log("  {s}\n", .{note});
    if (!audio and m.video_url != null and !split) {
        env.log("  install ffmpeg to get {s} instead\n", .{m.video_quality});
    }

    if (audio) {
        // Take the audio stream when there is one, else pull it out of the
        // video.
        const in: ffmpeg.Input = if (m.audio_url) |u| .{ .label = "audio", .url = u } else .{ .label = "video", .url = m.url.? };
        try ffmpeg.convert(env, ffmpeg_path.?, m.headers, dest, &.{in}, ffmpeg.audioArgs(format));
    } else if (split) {
        try ffmpeg.convert(env, ffmpeg_path.?, m.headers, dest, &.{
            .{ .label = "video", .url = m.video_url.? },
            .{ .label = "audio", .url = m.audio_url.? },
        }, ffmpeg.merge_args);
    } else {
        try download.download(env, m.url.?, m.headers, dest, "");
    }
    try env.stdout.print("{s}\n", .{dest});
}

test {
    std.testing.refAllDecls(@This());
    _ = cli;
    _ = download;
    _ = extractor;
    _ = ffmpeg;
    _ = os;
    _ = paths;
    _ = ytdlp;
    _ = @import("CookieJar.zig");
    _ = Diag;
    _ = @import("Media.zig");
    _ = @import("text.zig");
    _ = Url;
}
