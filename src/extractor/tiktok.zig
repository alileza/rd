//! TikTok videos (tiktok.com/@user/video/..., vm.tiktok.com/...,
//! vt.tiktok.com/...). The video page embeds the post as JSON, with
//! progressive MP4 URLs that only download with the cookies the page set.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extractor = @import("../extractor.zig");
const text = @import("../text.zig");
const CookieJar = @import("../CookieJar.zig");
const Url = @import("../Url.zig");
const Ctx = extractor.Ctx;
const Media = extractor.Media;

pub const site: extractor.Site = .{ .name = "tiktok", .match = match, .extract = extract };

fn match(url: Url) bool {
    return url.hostIs(&.{"tiktok.com"});
}

const Item = struct {
    id: []const u8 = "",
    desc: []const u8 = "",
    video: struct {
        playAddr: []const u8 = "",
        width: i64 = 0,
        height: i64 = 0,
        bitrateInfo: []const struct {
            Bitrate: i64 = 0,
            CodecType: []const u8 = "",
            PlayAddr: struct {
                Width: i64 = 0,
                Height: i64 = 0,
                UrlList: []const []const u8 = &.{},
            } = .{},
        } = &.{},
    } = .{},
};

fn extract(ctx: Ctx, url: Url) anyerror!Media {
    // Short links (vm./vt.tiktok.com) redirect to the video page.
    const id = videoId(url) orelse id: {
        const page = try extractor.fetchPage(ctx, url.raw, null);
        break :id videoId(page.url) orelse return ctx.fail("the link doesn't lead to a video", .{});
    };

    var jar: CookieJar = .{};
    const page_url = try std.fmt.allocPrint(ctx.alloc, "https://www.tiktok.com/@/video/{s}", .{id});
    const page = try extractor.fetchPage(ctx, page_url, &jar);
    const item = try parse(ctx, page.body);

    const best = bestStream(item) orelse return ctx.fail("no video in the post: it may be a photo slideshow", .{});
    const cdn = Url.parse(ctx.alloc, best.addr) catch return ctx.fail("invalid video URL {s}", .{best.addr});

    var headers: std.ArrayList(std.http.Header) = .empty;
    try headers.append(ctx.alloc, .{ .name = "Referer", .value = "https://www.tiktok.com/" });
    if (try jar.header(ctx.alloc, cdn.host)) |cookie| {
        try headers.append(ctx.alloc, .{ .name = "Cookie", .value = cookie });
    }
    return .{
        .site = "tiktok",
        .id = id,
        .title = text.firstLine(item.desc),
        .url = best.addr,
        .quality = try std.fmt.allocPrint(ctx.alloc, "{d}p", .{@min(best.width, best.height)}),
        .headers = headers.items,
    };
}

/// Matches /(?:video|v)/(\d+) in the URL's path.
fn videoId(url: Url) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, url.path, i, '/')) |slash| : (i = slash + 1) {
        for ([_][]const u8{ "video/", "v/" }) |prefix| {
            if (!std.mem.startsWith(u8, url.path[slash + 1 ..], prefix)) continue;
            const rest = url.path[slash + 1 + prefix.len ..];
            const n = text.digits(rest);
            if (n > 0) return rest[0..n];
        }
    }
    return null;
}

fn parse(ctx: Ctx, page: []const u8) !Item {
    var scripts: text.ScriptIterator = .{
        .s = page,
        .open = "<script id=\"__UNIVERSAL_DATA_FOR_REHYDRATION__\"",
    };
    const data = scripts.next() orelse return ctx.fail("no post data on the page", .{});
    const Data = struct {
        __DEFAULT_SCOPE__: struct {
            @"webapp.video-detail": struct {
                statusCode: i64 = 0,
                statusMsg: []const u8 = "",
                itemInfo: struct {
                    itemStruct: Item = .{},
                } = .{},
            } = .{},
        } = .{},
    };
    const parsed = extractor.parseJson(Data, ctx.alloc, data) catch |err|
        return ctx.fail("post data: {s}", .{@errorName(err)});
    const d = parsed.__DEFAULT_SCOPE__.@"webapp.video-detail";
    if (d.statusCode != 0) {
        const msg = if (d.statusMsg.len > 0)
            d.statusMsg
        else
            try std.fmt.allocPrint(ctx.alloc, "status {d}", .{d.statusCode});
        return ctx.fail("video unavailable (it may be private or deleted): {s}", .{msg});
    }
    return d.itemInfo.itemStruct;
}

const Stream = struct { addr: []const u8, width: i64, height: i64 };

/// Returns the highest-bitrate H.264 stream, falling back to playAddr.
/// H.265 variants are skipped since not every player handles them.
fn bestStream(it: Item) ?Stream {
    var best: ?Stream = null;
    var best_bitrate: i64 = -1;
    for (it.video.bitrateInfo) |b| {
        if (!std.mem.eql(u8, b.CodecType, "h264") or b.PlayAddr.UrlList.len == 0 or b.Bitrate <= best_bitrate) continue;
        best_bitrate = b.Bitrate;
        best = .{ .addr = b.PlayAddr.UrlList[0], .width = b.PlayAddr.Width, .height = b.PlayAddr.Height };
    }
    if (best == null and it.video.playAddr.len > 0) {
        best = .{ .addr = it.video.playAddr, .width = it.video.width, .height = it.video.height };
    }
    return best;
}

test videoId {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqualStrings("6718335390845095173", videoId(try Url.parse(alloc, "https://www.tiktok.com/@scout2015/video/6718335390845095173?lang=en")).?);
    try testing.expectEqualStrings("6718335390845095173", videoId(try Url.parse(alloc, "https://m.tiktok.com/v/6718335390845095173.html")).?);
    try testing.expectEqual(null, videoId(try Url.parse(alloc, "https://vm.tiktok.com/ZMh9Xyz12/")));
}

test parse {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: @import("../Diag.zig") = .{};
    const ctx: Ctx = .{ .alloc = arena.allocator(), .client = undefined, .diag = &diag };

    const page = "<script id=\"__UNIVERSAL_DATA_FOR_REHYDRATION__\" type=\"application/json\">" ++
        "{\"__DEFAULT_SCOPE__\":{\"webapp.video-detail\":{\"statusCode\":0,\"itemInfo\":{\"itemStruct\":{\"id\":\"1\",\"desc\":\"hi\\nthere\",\"video\":{" ++
        "\"playAddr\":\"fallback\",\"width\":576,\"height\":1024,\"bitrateInfo\":[" ++
        "{\"Bitrate\":900,\"CodecType\":\"h264\",\"PlayAddr\":{\"Width\":540,\"Height\":960,\"UrlList\":[\"low\"]}}," ++
        "{\"Bitrate\":3000,\"CodecType\":\"h265_hvc1\",\"PlayAddr\":{\"Width\":720,\"Height\":1280,\"UrlList\":[\"hevc\"]}}," ++
        "{\"Bitrate\":2000,\"CodecType\":\"h264\",\"PlayAddr\":{\"Width\":576,\"Height\":1024,\"UrlList\":[\"best\",\"backup\"]}}" ++
        "]}}}}}}</script>";
    const item = try parse(ctx, page);
    try testing.expectEqualStrings("hi", text.firstLine(item.desc));
    const best = bestStream(item).?;
    try testing.expectEqualStrings("best", best.addr);
    try testing.expectEqual(576, best.width);
    try testing.expectEqual(1024, best.height);

    try testing.expectError(error.Reported, parse(ctx, "<script id=\"__UNIVERSAL_DATA_FOR_REHYDRATION__\" type=\"application/json\">" ++
        "{\"__DEFAULT_SCOPE__\":{\"webapp.video-detail\":{\"statusCode\":10204,\"statusMsg\":\"item doesn't exist\"}}}</script>"));
    try testing.expectEqualStrings("video unavailable (it may be private or deleted): item doesn't exist", diag.msg);
}
