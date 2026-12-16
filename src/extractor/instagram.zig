//! Instagram reels and video posts (instagram.com/reel/..., /p/...,
//! /<user>/reel/..., /share/...). Public posts embed the post as JSON in the
//! page for logged-out visitors, with progressive MP4 URLs (H.264 + AAC,
//! usually 720p). The page's DASH manifest goes up to 1080p, but only in VP9.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extractor = @import("../extractor.zig");
const text = @import("../text.zig");
const Url = @import("../Url.zig");
const Ctx = extractor.Ctx;
const Media = extractor.Media;

pub const site: extractor.Site = .{ .name = "instagram", .match = match, .extract = extract };

fn match(url: Url) bool {
    return url.hostIs(&.{ "instagram.com", "instagr.am" });
}

const Post = struct {
    code: []const u8 = "",
    has_audio: ?bool = null,
    video_versions: []const VideoVersion = &.{},
    carousel_media: []const Post = &.{},
    caption: ?struct {
        text: []const u8 = "",
    } = null,
};

const VideoVersion = struct {
    url: []const u8 = "",
    width: i64 = 0,
    height: i64 = 0,
};

fn extract(ctx: Ctx, url: Url) anyerror!Media {
    // Share links (instagram.com/share/...) redirect to the post.
    const code = postCode(url.path) orelse code: {
        const page = try extractor.fetchPage(ctx, url.raw, null);
        break :code postCode(page.url.path) orelse return ctx.fail("the link doesn't lead to a post", .{});
    };

    // /reels/<code>/ pages carry no post data; /p/<code>/ works for every post.
    const page_url = try std.fmt.allocPrint(ctx.alloc, "https://www.instagram.com/p/{s}/", .{code});
    const page = try extractor.fetchPage(ctx, page_url, null);
    if (std.mem.startsWith(u8, page.url.path, "/accounts/login")) {
        return ctx.fail("instagram redirected to login: the post is private or rate-limited", .{});
    }
    const post = try findPost(ctx.alloc, page.body, code) orelse
        return ctx.fail("no post data on the page: the post may be private, deleted or age-restricted", .{});

    const found = bestVideo(post) orelse return ctx.fail("no video in the post", .{});
    const title = if (post.caption) |c| text.firstLine(c.text) else "";
    return .{
        .site = "instagram",
        .id = code,
        .title = std.mem.trim(u8, title, " \t\r\n"),
        .url = found.video.url,
        .quality = try quality(ctx.alloc, found.video),
        .headers = &.{.{ .name = "Referer", .value = "https://www.instagram.com/" }},
        .no_audio = found.item.has_audio == false,
    };
}

/// Matches /(?:p|reels?|tv)/([A-Za-z0-9_-]+) in `path`.
fn postCode(path: []const u8) ?[]const u8 {
    // /share/reel/<token>/ holds a share token, not the post's code.
    if (std.mem.startsWith(u8, path, "/share/")) return null;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, i, '/')) |slash| : (i = slash + 1) {
        for ([_][]const u8{ "p/", "reels/", "reel/", "tv/" }) |prefix| {
            if (!std.mem.startsWith(u8, path[slash + 1 ..], prefix)) continue;
            const rest = path[slash + 1 + prefix.len ..];
            var n: usize = 0;
            while (n < rest.len and (std.ascii.isAlphanumeric(rest[n]) or rest[n] == '_' or rest[n] == '-')) n += 1;
            if (n > 0) return rest[0..n];
        }
    }
    return null;
}

/// Looks through the page's JSON blobs for the post with `code`. The page
/// also carries the author's other posts, so matching the code matters.
fn findPost(alloc: Allocator, page: []const u8, code: []const u8) !?Post {
    const needle = try std.fmt.allocPrint(alloc, "\"code\":\"{s}\"", .{code});
    var scripts: text.ScriptIterator = .{ .s = page, .open = "<script type=\"application/json\"" };
    while (scripts.next()) |blob| {
        if (std.mem.indexOf(u8, blob, needle) == null) continue;
        const data = extractor.parseJson(std.json.Value, alloc, blob) catch continue;
        if (findObject(data, code)) |obj| {
            return std.json.parseFromValueLeaky(Post, alloc, obj, extractor.json_options) catch null;
        }
    }
    return null;
}

fn findObject(v: std.json.Value, code: []const u8) ?std.json.Value {
    switch (v) {
        .object => |obj| {
            if (obj.get("code")) |c| if (c == .string and std.mem.eql(u8, c.string, code) and obj.contains("media_type")) return v;
            for (obj.values()) |child| if (findObject(child, code)) |o| return o;
        },
        .array => |arr| for (arr.items) |child| if (findObject(child, code)) |o| return o,
        else => {},
    }
    return null;
}

const Found = struct {
    /// The post or carousel item the video belongs to, which carries its
    /// has_audio flag.
    item: Post,
    video: VideoVersion,
};

/// Returns the first (best) version of the post's video, or of the first
/// video in a carousel.
fn bestVideo(p: Post) ?Found {
    if (p.video_versions.len > 0) return .{ .item = p, .video = p.video_versions[0] };
    for (p.carousel_media) |item| if (bestVideo(item)) |f| return f;
    return null;
}

/// Uses the version's size when the page has it, else the encoding tag in
/// the URL's efg parameter (base64 JSON), e.g.
/// "xpv_progressive.INSTAGRAM.CLIPS.C3.720.dash_baseline_1_v1".
fn quality(alloc: Allocator, v: VideoVersion) ![]const u8 {
    if (v.width > 0 and v.height > 0) return std.fmt.allocPrint(alloc, "{d}p", .{@min(v.width, v.height)});

    const url = Url.parse(alloc, v.url) catch return "unknown";
    const efg = try url.queryGet(alloc, "efg") orelse return "unknown";
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(efg) catch return "unknown";
    const json = try alloc.alloc(u8, size);
    decoder.decode(json, efg) catch return "unknown";
    const tag = (extractor.parseJson(struct { vencode_tag: []const u8 = "" }, alloc, json) catch return "unknown").vencode_tag;

    // The first .(\d{3,4}). in the tag.
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, tag, i, '.')) |dot| : (i = dot + 1) {
        const n = text.digits(tag[dot + 1 ..]);
        if ((n == 3 or n == 4) and dot + 1 + n < tag.len and tag[dot + 1 + n] == '.') {
            return std.fmt.allocPrint(alloc, "{s}p", .{tag[dot + 1 .. dot + 1 + n]});
        }
    }
    return "unknown";
}

test postCode {
    const testing = std.testing;
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "/reel/DZX7v6Ao5rt/", "DZX7v6Ao5rt" },
        .{ "/p/DZX7v6Ao5rt/", "DZX7v6Ao5rt" },
        .{ "/reels/DZX7v6Ao5rt/", "DZX7v6Ao5rt" },
        .{ "/smorealicious/reel/DZX7v6Ao5rt/", "DZX7v6Ao5rt" },
        .{ "/tv/ABC_-1/", "ABC_-1" },
        .{ "/share/reel/BAe1xYz2/", null },
        .{ "/natgeo/", null },
    };
    for (cases) |c| {
        if (c[1]) |want| {
            try testing.expectEqualStrings(want, postCode(c[0]).?);
        } else {
            try testing.expectEqual(null, postCode(c[0]));
        }
    }
}

test findPost {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // The author's other posts come first, as on the real page.
    const page = "<script type=\"application/json\" data-sjs>{\"other\":\"x\"}</script>" ++
        "<script type=\"application/json\" data-sjs>{\"data\":{\"timeline\":[" ++
        "{\"code\":\"OTHER\",\"media_type\":2,\"video_versions\":[{\"url\":\"https://cdn/other.mp4\"}]}]," ++
        "\"media\":{\"code\":\"ABC\",\"media_type\":2,\"caption\":{\"text\":\"first line\\nsecond\"}," ++
        "\"video_versions\":[{\"type\":101,\"url\":\"https://cdn/a.mp4?efg=eyJ2ZW5jb2RlX3RhZyI6Inhwdl9wcm9ncmVzc2l2ZS5JTlNUQUdSQU0uQ0xJUFMuQzMuNzIwLmRhc2hfYmFzZWxpbmVfMV92MSJ9\"},{\"type\":102,\"url\":\"https://cdn/b.mp4\"}]}}}</script>";
    const post = (try findPost(alloc, page, "ABC")).?;
    const found = bestVideo(post).?;
    try testing.expect(std.mem.startsWith(u8, found.video.url, "https://cdn/a.mp"));
    try testing.expectEqualStrings("720p", try quality(alloc, found.video));
    try testing.expectEqualStrings("first line\nsecond", post.caption.?.text);
    try testing.expectEqual(null, try findPost(alloc, page, "MISSING"));
}

test "carousel" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const post: Post = .{ .carousel_media = &.{
        .{},
        .{ .video_versions = &.{.{ .url = "second", .width = 1080, .height = 1920 }} },
    } };
    const found = bestVideo(post).?;
    try testing.expectEqualStrings("second", found.video.url);
    try testing.expectEqualStrings("1080p", try quality(alloc, found.video));
    try testing.expectEqual(null, bestVideo(.{ .carousel_media = &.{.{}} }));

    // The has_audio flag comes from the carousel item, not the post.
    const silent = bestVideo(.{ .carousel_media = &.{
        .{ .video_versions = &.{.{ .url = "x" }}, .has_audio = false },
    } }).?;
    try testing.expectEqual(false, silent.item.has_audio);
}

test "has_audio" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_]struct { []const u8, bool }{
        .{ "{\"code\":\"A\",\"media_type\":2,\"has_audio\":false,\"video_versions\":[{\"url\":\"u\"}]}", true },
        .{ "{\"code\":\"A\",\"media_type\":2,\"has_audio\":true,\"video_versions\":[{\"url\":\"u\"}]}", false },
        .{ "{\"code\":\"A\",\"media_type\":2,\"video_versions\":[{\"url\":\"u\"}]}", false },
    };
    for (cases) |c| {
        const page = try std.fmt.allocPrint(alloc, "<script type=\"application/json\" data-sjs>{{\"media\":{s}}}</script>", .{c[0]});
        const post = (try findPost(alloc, page, "A")).?;
        try testing.expectEqual(c[1], post.has_audio == false);
    }
}
