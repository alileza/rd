//! Facebook reels, videos and share links (facebook.com/share/r/...,
//! fb.watch/...). Public posts embed progressive MP4 URLs in the page's JSON,
//! so no login or DASH muxing is needed. The SD file is H.264; the HD one
//! can be VP9.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extractor = @import("../extractor.zig");
const text = @import("../text.zig");
const Url = @import("../Url.zig");
const Ctx = extractor.Ctx;
const Media = extractor.Media;

pub const site: extractor.Site = .{ .name = "facebook", .match = match, .extract = extract };

fn match(url: Url) bool {
    return url.hostIs(&.{ "facebook.com", "fb.watch", "fb.com" });
}

/// Keys holding direct MP4 URLs, best first. The browser_native_* keys are
/// used by the current web UI, playable_url* by older layouts.
const url_keys = [_]struct { key: []const u8, quality: []const u8 }{
    .{ .key = "browser_native_hd_url", .quality = "hd" },
    .{ .key = "playable_url_quality_hd", .quality = "hd" },
    .{ .key = "browser_native_sd_url", .quality = "sd" },
    .{ .key = "playable_url", .quality = "sd" },
};

fn extract(ctx: Ctx, url: Url) anyerror!Media {
    // m./mbasic./web. serve different markup; the www page is the one we parse.
    const target = if (url.hostIs(&.{"facebook.com"}))
        try std.fmt.allocPrint(ctx.alloc, "https://www.facebook.com{s}{s}{s}", .{
            url.raw_path,
            if (url.query.len > 0) "?" else "",
            url.query,
        })
    else
        url.raw;

    const page = try extractor.fetchPage(ctx, target, null);
    if (std.mem.startsWith(u8, page.url.path, "/login")) {
        return ctx.fail("facebook redirected to login: the post is private or rate-limited", .{});
    }

    const id = try videoId(ctx.alloc, page.url, page.body);
    for (url_keys) |k| {
        if (try jsonStringNear(ctx.alloc, page.body, k.key, id)) |v| {
            return .{
                .site = "facebook",
                .id = id,
                .title = try title(ctx.alloc, page.body),
                .url = v,
                .quality = k.quality,
                .headers = &.{.{ .name = "Referer", .value = "https://www.facebook.com/" }},
            };
        }
    }
    return ctx.fail("no video found on the page: the post may be private, require login, or not be a video", .{});
}

/// Finds the video's ID in the URL, else in the page. IDs end up in the
/// output file name, so only digits are accepted.
fn videoId(alloc: Allocator, final: Url, page: []const u8) Allocator.Error![]const u8 {
    if (pathId(final.path)) |id| return id;
    if (try final.queryGet(alloc, "v")) |v| {
        if (v.len > 0 and text.digits(v) == v.len) return v;
    }
    var rest = page;
    const needle = "\"video_id\":\"";
    while (std.mem.indexOf(u8, rest, needle)) |i| {
        rest = rest[i + needle.len ..];
        const n = text.digits(rest);
        if (n > 0 and n < rest.len and rest[n] == '"') return rest[0..n];
    }
    return "unknown";
}

/// Matches /(?:reel|videos|watch/live)/(?:[^/]+/)?(\d+) in `path`.
fn pathId(path: []const u8) ?[]const u8 {
    for (path, 0..) |c, i| {
        if (c != '/') continue;
        for ([_][]const u8{ "reel/", "videos/", "watch/live/" }) |prefix| {
            if (!std.mem.startsWith(u8, path[i + 1 ..], prefix)) continue;
            const rest = path[i + 1 + prefix.len ..];
            // One more path segment may come before the ID.
            if (std.mem.indexOfScalar(u8, rest, '/')) |slash| if (slash > 0) {
                const after = rest[slash + 1 ..];
                const n = text.digits(after);
                if (n > 0) return after[0..n];
            };
            const n = text.digits(rest);
            if (n > 0) return rest[0..n];
        }
    }
    return null;
}

/// og:description is the post text; og:title prefixes it with view counts.
fn title(alloc: Allocator, page: []const u8) Allocator.Error![]const u8 {
    for ([_][]const u8{
        "<meta property=\"og:description\" content=\"",
        "<meta property=\"og:title\" content=\"",
    }) |prefix| {
        if (text.between(page, prefix, "\"")) |t| {
            return text.firstLine(try text.htmlUnescape(alloc, t));
        }
    }
    return "";
}

/// Returns the string value of "key": in page. Pages can carry several
/// videos (e.g. suggested reels), so when there are multiple matches it picks
/// the one closest to the target video's "id" field.
fn jsonStringNear(alloc: Allocator, page: []const u8, key: []const u8, id: []const u8) Allocator.Error!?[]const u8 {
    const needle = try std.fmt.allocPrint(alloc, "\"{s}\":", .{key});
    const Hit = struct { pos: usize, val: []const u8 };
    var hits: std.ArrayList(Hit) = .empty;
    var off: usize = 0;
    while (std.mem.indexOfPos(u8, page, off, needle)) |pos| {
        off = pos + needle.len;
        if (try text.jsonString(alloc, page[off..])) |v| {
            if (v.len > 0) try hits.append(alloc, .{ .pos = pos, .val = v });
        }
    }
    if (hits.items.len == 0) return null;
    if (hits.items.len == 1 or id.len == 0) return hits.items[0].val;

    const id_needle = try std.fmt.allocPrint(alloc, "\"id\":\"{s}\"", .{id});
    var id_pos: std.ArrayList(usize) = .empty;
    off = 0;
    while (std.mem.indexOfPos(u8, page, off, id_needle)) |pos| {
        try id_pos.append(alloc, pos);
        off = pos + id_needle.len;
    }
    if (id_pos.items.len == 0) return hits.items[0].val;

    var best = hits.items[0].val;
    var best_dist: ?usize = null;
    for (hits.items) |h| {
        for (id_pos.items) |p| {
            const d = if (h.pos > p) h.pos - p else p - h.pos;
            if (best_dist == null or d < best_dist.?) {
                best = h.val;
                best_dist = d;
            }
        }
    }
    return best;
}

test jsonStringNear {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const page =
        \\{"video":{"id":"111","browser_native_hd_url":"https:\/\/cdn\/a.mp4?x=1%3D"}}
    ++
        \\{"video":{"id":"222","browser_native_hd_url":null}}
    ++
        \\{"video":{"browser_native_hd_url":"https:\/\/cdn\/b.mp4","id":"333"}}
    ;
    const cases = [_][2][]const u8{
        .{ "111", "https://cdn/a.mp4?x=1%3D" },
        .{ "333", "https://cdn/b.mp4" },
        .{ "", "https://cdn/a.mp4?x=1%3D" },
        .{ "999", "https://cdn/a.mp4?x=1%3D" },
    };
    for (cases) |c| {
        try testing.expectEqualStrings(c[1], (try jsonStringNear(alloc, page, "browser_native_hd_url", c[0])).?);
    }
    try testing.expectEqual(null, try jsonStringNear(alloc, page, "playable_url", "111"));
}

test videoId {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_][3][]const u8{
        .{ "https://www.facebook.com/reel/1234567890", "", "1234567890" },
        .{ "https://www.facebook.com/Page/videos/9876/", "", "9876" },
        .{ "https://www.facebook.com/videos/9876/", "", "9876" },
        .{ "https://www.facebook.com/watch/?v=10155529876156509", "", "10155529876156509" },
        .{ "https://www.facebook.com/watch/?v=98765", "\"video_id\":\"111\"", "98765" },
        // The ID becomes the file name, so anything but digits is ignored.
        .{ "https://www.facebook.com/watch/?v=../../tmp/evil", "\"video_id\":\"222\"", "222" },
        .{ "https://www.facebook.com/watch/?v=abc/def", "", "unknown" },
    };
    for (cases) |c| {
        try testing.expectEqualStrings(c[2], try videoId(alloc, try Url.parse(alloc, c[0]), c[1]));
    }
}

test title {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const page = "<meta property=\"og:title\" content=\"1M views\"><meta property=\"og:description\" content=\"It&#039;s here\nmore\">";
    try testing.expectEqualStrings("It's here", try title(arena.allocator(), page));
}
