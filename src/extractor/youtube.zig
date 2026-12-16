//! YouTube videos and Shorts (youtube.com/watch?v=..., /shorts/..., /live/...,
//! /embed/..., youtu.be/...). rd asks the InnerTube player API as the Apple
//! Vision Pro app, whose stream URLs need no signature deciphering, PO token
//! or JavaScript, then as the Android app if that fails. These are the
//! clients yt-dlp uses when it has no JavaScript runtime.
//!
//! Higher qualities come as separate H.264 video and AAC audio streams, in
//! Media.video_url and audio_url. The Android app also gets a 360p
//! progressive (video + audio) stream; the Vision Pro app gets none.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extractor = @import("../extractor.zig");
const Client = @import("../Client.zig");
const Url = @import("../Url.zig");
const Ctx = extractor.Ctx;
const Media = extractor.Media;

pub const site: extractor.Site = .{ .name = "youtube", .match = match, .extract = extract };

fn match(url: Url) bool {
    return url.hostIs(&.{ "youtube.com", "youtu.be", "youtube-nocookie.com" });
}

const player_url = "https://www.youtube.com/youtubei/v1/player?prettyPrint=false";

/// An InnerTube client rd poses as: the context.client fields of the player
/// request, and its X-YouTube-Client-Name number.
const ClientInfo = struct {
    id: []const u8,
    context: Context,

    const Context = struct {
        clientName: []const u8,
        clientVersion: []const u8,
        deviceMake: ?[]const u8 = null,
        deviceModel: ?[]const u8 = null,
        userAgent: []const u8,
        androidSdkVersion: ?u32 = null,
        osName: []const u8,
        osVersion: []const u8,
        hl: []const u8 = "en",
        gl: []const u8 = "US",
        visitorData: ?[]const u8 = null,
    };
};

/// Tried in order, as in yt-dlp's INNERTUBE_CLIENTS.
const clients = [_]ClientInfo{
    .{ .id = "101", .context = .{
        .clientName = "VISIONOS",
        .clientVersion = "1.02",
        .deviceMake = "Apple",
        .deviceModel = "RealityDevice17,1",
        .userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        .osName = "visionOS",
        .osVersion = "26.5.23O471",
    } },
    .{ .id = "3", .context = .{
        .clientName = "ANDROID",
        .clientVersion = "20.10.38",
        .userAgent = "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip",
        .androidSdkVersion = 34,
        .osName = "Android",
        .osVersion = "14",
    } },
};

const Player = struct {
    responseContext: struct {
        visitorData: []const u8 = "",
    } = .{},
    playabilityStatus: struct {
        status: []const u8 = "",
        reason: []const u8 = "",
    } = .{},
    videoDetails: struct {
        title: []const u8 = "",
    } = .{},
    streamingData: struct {
        formats: []Format = &.{},
        adaptiveFormats: []Format = &.{},
    } = .{},
};

const Format = struct {
    itag: i64 = 0,
    url: []const u8 = "",
    mimeType: []const u8 = "",
    bitrate: i64 = 0,
    width: i64 = 0,
    height: i64 = 0,
    qualityLabel: []const u8 = "",
    /// Unset on some progressive formats.
    contentLength: []const u8 = "",
    /// Dynamic-range-compressed audio, an alternative to the normal track.
    isDrc: bool = false,
    /// Set on videos with several audio languages.
    audioTrack: ?struct {
        audioIsDefault: bool = false,
    } = null,

    /// The short side of the frame, so a 1080x1920 Short counts as 1080p.
    fn res(f: Format) i64 {
        return @min(f.width, f.height);
    }

    fn quality(f: Format, alloc: Allocator) Allocator.Error![]const u8 {
        if (f.qualityLabel.len > 0) return f.qualityLabel;
        return std.fmt.allocPrint(alloc, "{d}p", .{f.res()});
    }
};

fn extract(ctx: Ctx, url: Url) anyerror!Media {
    const id = videoId(url) orelse return ctx.fail("no video ID in the URL", .{});

    var unreachable_media: ?Media = null;
    var first_err: ?anyerror = null;
    var first_msg: []const u8 = "";
    for (clients, 0..) |cl, i| {
        const m = extractAs(ctx, id, cl) catch |err| {
            if (first_err == null) {
                first_err = err;
                first_msg = ctx.diag.msg;
            }
            continue;
        };
        if (m.unreachable_reason != null) {
            if (unreachable_media == null) unreachable_media = m;
            continue;
        }
        // Without ffmpeg, rd needs a single file with video and audio,
        // which only some clients get. Take a later client's for that.
        var media = m;
        for (clients[i + 1 ..]) |next| {
            if (media.url != null) break;
            const n = extractAs(ctx, id, next) catch continue;
            if (n.url) |u| {
                media.url = u;
                media.quality = n.quality;
            }
        }
        return media;
    }
    if (unreachable_media) |m| return m;
    ctx.diag.msg = first_msg;
    return first_err.?;
}

/// Gets the streams of video `id` as client `cl`.
fn extractAs(ctx: Ctx, id: []const u8, cl: ClientInfo) !Media {
    var p = try fetchPlayer(ctx, id, cl, null);
    // Without a visitor ID, YouTube asks some clients to sign in to prove
    // they're not a bot, and hands out an ID in the same answer. Asking again
    // with it passes.
    if (std.mem.eql(u8, p.playabilityStatus.status, "LOGIN_REQUIRED") and p.responseContext.visitorData.len > 0) {
        p = try fetchPlayer(ctx, id, cl, p.responseContext.visitorData);
    }
    const status = p.playabilityStatus;
    if (!std.mem.eql(u8, status.status, "OK")) {
        const reason = if (status.reason.len > 0)
            status.reason
        else
            try std.ascii.allocLowerString(ctx.alloc, status.status);
        return ctx.fail("video unavailable: {s}", .{reason});
    }

    const picked = pick(p.streamingData.formats, p.streamingData.adaptiveFormats);
    if (picked.prog == null and (picked.video == null or picked.audio == null)) {
        return ctx.fail("no downloadable MP4 streams for this video", .{});
    }
    var m: Media = .{ .site = "youtube", .id = id, .title = p.videoDetails.title };
    if (picked.prog) |prog| {
        m.url = prog.url;
        m.quality = try prog.quality(ctx.alloc);
    }

    // For some clients, some videos serve only the first part of their
    // separate streams without a PO token, which rd can't make, and answer
    // 403 after that. Their progressive stream still downloads in full, so
    // fall back to it when the end of a separate stream is out of reach.
    if (picked.audio) |audio| if (reachesEnd(ctx, audio)) {
        m.audio_url = audio.url;
        if (picked.video) |video| {
            if ((picked.prog == null or video.res() > picked.prog.?.res()) and reachesEnd(ctx, video)) {
                m.video_url = video.url;
                m.video_quality = try video.quality(ctx.alloc);
            }
        }
    };
    if (m.url == null and m.video_url == null) {
        // Nothing to fall back to. The next client may fare better, and
        // yt-dlp, which solves YouTube's JavaScript challenges, can still get
        // these.
        return .{
            .site = m.site,
            .id = id,
            .title = m.title,
            .unreachable_reason = "YouTube cuts off every stream of this video after the first MiB for clients without a PO token, which rd can't make",
        };
    }
    if (picked.video) |video| if (picked.prog) |prog| {
        if (video.res() > prog.res() and m.video_url == null) {
            m.note = try std.fmt.allocPrint(ctx.alloc, "YouTube cuts off this video's {s} stream for rd, so it's {s}", .{
                try video.quality(ctx.alloc),
                m.quality,
            });
        }
    };
    return m;
}

/// Whether the last byte of `f` can be downloaded.
fn reachesEnd(ctx: Ctx, f: Format) bool {
    const len = std.fmt.parseInt(u64, f.contentLength, 10) catch 0;
    if (len == 0) return true; // can't tell; let the download find out
    const range = std.fmt.allocPrint(ctx.alloc, "bytes={d}-{d}", .{ len - 1, len - 1 }) catch return false;
    const resp = ctx.client.send(.{
        .url = f.url,
        .headers = &.{.{ .name = "Range", .value = range }},
        .compressed = false,
    }) catch return false;
    defer resp.deinit();
    return resp.status == .partial_content;
}

fn videoId(url: Url) ?[]const u8 {
    const id = if (url.hostIs(&.{"youtu.be"}))
        std.mem.trim(u8, url.path, "/")
    else if (std.mem.eql(u8, url.path, "/watch"))
        queryValue(url.query, "v") orelse ""
    else
        pathId(url.path) orelse "";
    return if (isId(id)) id else null;
}

/// The raw value of `key` in `query`. Video IDs never need decoding, and
/// anything that does isn't one.
fn queryValue(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

/// Matches ^/(?:shorts|live|embed|v|e)/([A-Za-z0-9_-]{11}).
fn pathId(path: []const u8) ?[]const u8 {
    for ([_][]const u8{ "/shorts/", "/live/", "/embed/", "/v/", "/e/" }) |prefix| {
        if (std.mem.startsWith(u8, path, prefix) and path.len >= prefix.len + 11) {
            const id = path[prefix.len..][0..11];
            if (isId(id)) return id;
        }
    }
    return null;
}

fn isId(s: []const u8) bool {
    if (s.len != 11) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

fn fetchPlayer(ctx: Ctx, id: []const u8, cl: ClientInfo, visitor_data: ?[]const u8) !Player {
    var context = cl.context;
    context.visitorData = visitor_data;
    const body = try std.json.Stringify.valueAlloc(ctx.alloc, .{
        .videoId = id,
        .context = .{ .client = context },
        .contentCheckOk = true,
        .racyCheckOk = true,
    }, .{ .emit_null_optional_fields = false });

    var headers: std.ArrayList(std.http.Header) = .empty;
    try headers.appendSlice(ctx.alloc, &.{
        .{ .name = "X-YouTube-Client-Name", .value = cl.id },
        .{ .name = "X-YouTube-Client-Version", .value = cl.context.clientVersion },
    });
    if (visitor_data) |v| try headers.append(ctx.alloc, .{ .name = "X-Goog-Visitor-Id", .value = v });

    const resp = try ctx.client.send(.{
        .method = .POST,
        .url = player_url,
        .user_agent = cl.context.userAgent,
        .content_type = "application/json",
        .payload = body,
        .headers = headers.items,
    });
    defer resp.deinit();
    if (resp.status != .ok) return ctx.fail("player API: {s}", .{resp.statusText(ctx.alloc)});
    const data = try resp.body(ctx.alloc);
    return extractor.parseJson(Player, ctx.alloc, data) catch |err|
        ctx.fail("player API: {s}", .{@errorName(err)});
}

const Picked = struct { prog: ?Format = null, video: ?Format = null, audio: ?Format = null };

/// Returns the best progressive MP4, the best H.264 video-only stream and the
/// best AAC audio stream. H.264 + AAC is what plays everywhere, so VP9 and
/// AV1 are skipped even when they go higher.
fn pick(formats: []const Format, adaptive: []const Format) Picked {
    var p: Picked = .{};
    for (formats) |f| {
        if (f.url.len > 0 and std.mem.startsWith(u8, f.mimeType, "video/mp4") and
            (p.prog == null or f.res() > p.prog.?.res())) p.prog = f;
    }
    for (adaptive) |f| {
        if (f.url.len == 0) continue;
        if (std.mem.startsWith(u8, f.mimeType, "video/mp4; codecs=\"avc1")) {
            if (p.video == null or f.res() > p.video.?.res()) p.video = f;
        } else if (std.mem.startsWith(u8, f.mimeType, "audio/mp4; codecs=\"mp4a")) {
            if (f.isDrc) continue;
            if (f.audioTrack) |t| if (!t.audioIsDefault) continue;
            if (p.audio == null or f.bitrate > p.audio.?.bitrate) p.audio = f;
        }
    }
    return p;
}

test videoId {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10", "dQw4w9WgXcQ" },
        .{ "https://m.youtube.com/watch?v=dQw4w9WgXcQ", "dQw4w9WgXcQ" },
        .{ "https://www.youtube.com/shorts/1DhIUBsaaVc?feature=share", "1DhIUBsaaVc" },
        .{ "https://youtube.com/live/dQw4w9WgXcQ", "dQw4w9WgXcQ" },
        .{ "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ", "dQw4w9WgXcQ" },
        .{ "https://youtu.be/dQw4w9WgXcQ?si=abc", "dQw4w9WgXcQ" },
        .{ "https://www.youtube.com/@YouTube", null },
        .{ "https://www.youtube.com/watch?v=short", null },
    };
    for (cases) |c| {
        const got = videoId(try Url.parse(alloc, c[0]));
        if (c[1]) |want| {
            try testing.expectEqualStrings(want, got.?);
        } else {
            try testing.expectEqual(null, got);
        }
    }
}

test pick {
    const testing = std.testing;
    const formats = [_]Format{
        .{ .itag = 18, .url = "18", .mimeType = "video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"", .width = 640, .height = 360 },
    };
    const adaptive = [_]Format{
        .{ .itag = 399, .url = "399", .mimeType = "video/mp4; codecs=\"av01.0.08M.08\"", .width = 1920, .height = 1080 },
        .{ .itag = 136, .url = "136", .mimeType = "video/mp4; codecs=\"avc1.4d401f\"", .width = 1280, .height = 720 },
        .{ .itag = 248, .url = "248", .mimeType = "video/webm; codecs=\"vp9\"", .width = 1920, .height = 1080 },
        // Vertical: 1080x1920 is 1080p and beats 720p.
        .{ .itag = 137, .url = "137", .mimeType = "video/mp4; codecs=\"avc1.640028\"", .width = 1080, .height = 1920 },
        .{ .itag = 139, .url = "139", .mimeType = "audio/mp4; codecs=\"mp4a.40.5\"", .bitrate = 50000 },
        .{ .itag = 140, .url = "140-drc", .mimeType = "audio/mp4; codecs=\"mp4a.40.2\"", .bitrate = 140000, .isDrc = true },
        .{ .itag = 140, .url = "140-dub", .mimeType = "audio/mp4; codecs=\"mp4a.40.2\"", .bitrate = 150000, .audioTrack = .{ .audioIsDefault = false } },
        .{ .itag = 140, .url = "140", .mimeType = "audio/mp4; codecs=\"mp4a.40.2\"", .bitrate = 130000 },
        .{ .itag = 251, .url = "251", .mimeType = "audio/webm; codecs=\"opus\"", .bitrate = 160000 },
    };
    const p = pick(&formats, &adaptive);
    try testing.expectEqualStrings("18", p.prog.?.url);
    try testing.expectEqualStrings("137", p.video.?.url);
    try testing.expectEqualStrings("140", p.audio.?.url);

    const none = pick(&.{}, &.{});
    try testing.expect(none.prog == null and none.video == null and none.audio == null);
}

test "parse player response" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try extractor.parseJson(Player, arena.allocator(),
        \\{"responseContext":{"visitorData":"Cgt"},"playabilityStatus":{"status":"OK"},
        \\"videoDetails":{"title":"T","extra":[1,2]},"streamingData":{"adaptiveFormats":[
        \\{"itag":140,"url":"u","mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":130000,
        \\"contentLength":"3012745","audioTrack":{"audioIsDefault":true,"id":"en"}}]}}
    );
    try testing.expectEqualStrings("Cgt", p.responseContext.visitorData);
    try testing.expectEqualStrings("3012745", p.streamingData.adaptiveFormats[0].contentLength);
    try testing.expect(p.streamingData.adaptiveFormats[0].audioTrack.?.audioIsDefault);
}
