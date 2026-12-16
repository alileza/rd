//! Posts on X/Twitter (x.com/<user>/status/..., twitter.com/...). rd reads the
//! post from the syndication API behind X's embed widget, which needs no
//! login and lists progressive MP4s.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extractor = @import("../extractor.zig");
const text = @import("../text.zig");
const Url = @import("../Url.zig");
const Ctx = extractor.Ctx;
const Media = extractor.Media;

pub const site: extractor.Site = .{ .name = "x", .match = match, .extract = extract };

fn match(url: Url) bool {
    return url.hostIs(&.{ "x.com", "twitter.com" });
}

const Tweet = struct {
    __typename: []const u8 = "",
    text: []const u8 = "",
    mediaDetails: []const XMedia = &.{},
    /// The post this one quotes, if any.
    quoted_tweet: ?struct {
        mediaDetails: []const XMedia = &.{},
    } = null,
};

const XMedia = struct {
    type: []const u8 = "",
    video_info: struct {
        variants: []const Variant = &.{},
    } = .{},
};

const Variant = struct {
    bitrate: i64 = 0,
    content_type: []const u8 = "",
    url: []const u8 = "",
};

fn extract(ctx: Ctx, url: Url) anyerror!Media {
    const id = postId(url.path) orelse return ctx.fail("no post ID in the URL", .{});
    const t = try fetchTweet(ctx, id);
    if (std.mem.eql(u8, t.__typename, "TweetTombstone")) {
        return ctx.fail("post unavailable: it may be deleted, private or age-restricted", .{});
    }

    var media: std.ArrayList(XMedia) = .empty;
    try media.appendSlice(ctx.alloc, t.mediaDetails);
    if (t.quoted_tweet) |q| try media.appendSlice(ctx.alloc, q.mediaDetails);
    const v = best(media.items) orelse return ctx.fail("no video in the post", .{});

    return .{
        .site = "x",
        .id = id,
        .title = text.firstLine(std.mem.trim(u8, try stripLinks(ctx.alloc, t.text), " \t\r\n")),
        .url = v.url,
        .quality = if (frameSize(v.url)) |size|
            try std.fmt.allocPrint(ctx.alloc, "{d}p", .{@min(size[0], size[1])})
        else
            "unknown",
    };
}

/// Matches /status(?:es)?/(\d+) in `path`.
fn postId(path: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, path, i, "/status")) |start| : (i = start + 1) {
        const rest = path[start + "/status".len ..];
        for ([_][]const u8{ "es/", "/" }) |sep| {
            if (std.mem.startsWith(u8, rest, sep)) {
                const after = rest[sep.len..];
                const n = text.digits(after);
                if (n > 0) return after[0..n];
            }
        }
    }
    return null;
}

/// Finds the first /<w>x<h>/ in a video URL, e.g. /vid/avc1/1920x1080/.
fn frameSize(url: []const u8) ?[2]u64 {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, url, i, '/')) |slash| : (i = slash + 1) {
        const rest = url[slash + 1 ..];
        const w = text.digits(rest);
        if (w == 0 or w >= rest.len or rest[w] != 'x') continue;
        const after = rest[w + 1 ..];
        const h = text.digits(after);
        if (h == 0 or h >= after.len or after[h] != '/') continue;
        return .{
            std.fmt.parseInt(u64, rest[0..w], 10) catch continue,
            std.fmt.parseInt(u64, after[0..h], 10) catch continue,
        };
    }
    return null;
}

/// Removes t.co links, and the space before them, from a post's text.
fn stripLinks(alloc: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const link = "https://t.co/";
    if (std.mem.indexOf(u8, s, link) == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, link)) |start| {
        const end_link = start + link.len;
        var end = end_link;
        while (end < s.len and !std.ascii.isWhitespace(s[end])) end += 1;
        if (end == end_link) {
            // \S+ needs at least one character after the slash.
            try out.appendSlice(alloc, s[i..end_link]);
            i = end_link;
            continue;
        }
        var keep = start;
        while (keep > i and std.ascii.isWhitespace(s[keep - 1])) keep -= 1;
        try out.appendSlice(alloc, s[i..keep]);
        i = end;
    }
    try out.appendSlice(alloc, s[i..]);
    return out.items;
}

fn fetchTweet(ctx: Ctx, id: []const u8) !Tweet {
    var token_buf: [32]u8 = undefined;
    const url = try std.fmt.allocPrint(
        ctx.alloc,
        "https://cdn.syndication.twimg.com/tweet-result?id={s}&lang=en&token={s}",
        .{ id, token(&token_buf, id) },
    );
    const resp = try ctx.client.send(.{ .url = url });
    defer resp.deinit();
    if (resp.status == .not_found) return ctx.fail("post not found", .{});
    if (resp.status != .ok) return ctx.fail("syndication API: {s}", .{resp.statusText(ctx.alloc)});
    const body = try resp.body(ctx.alloc);
    return extractor.parseJson(Tweet, ctx.alloc, body) catch |err|
        ctx.fail("syndication API: {s}", .{@errorName(err)});
}

/// Returns the highest-bitrate MP4 of the first video or GIF in `media`.
fn best(media: []const XMedia) ?Variant {
    for (media) |md| {
        if (!std.mem.eql(u8, md.type, "video") and !std.mem.eql(u8, md.type, "animated_gif")) continue;
        var top: ?Variant = null;
        for (md.video_info.variants) |v| {
            if (std.mem.eql(u8, v.content_type, "video/mp4") and (top == null or v.bitrate > top.?.bitrate)) top = v;
        }
        if (top) |v| return v;
    }
    return null;
}

/// The token X's embed widget sends along with a post ID:
/// ((id / 1e15) * Math.PI).toString(36) with zeros and the dot removed. The
/// fraction digits follow V8, which stops as soon as they identify the
/// number.
fn token(buf: *[32]u8, id: []const u8) []const u8 {
    const n = std.fmt.parseFloat(f64, id) catch 0;
    const v: f64 = n / 1e15 * std.math.pi;
    var ip: f64 = @trunc(v);
    var fp: f64 = v - ip;
    var delta: f64 = @max(0.5 * (std.math.nextAfter(f64, v, std.math.inf(f64)) - v), std.math.floatTrueMin(f64));

    var frac: [1100]u8 = undefined;
    var len: usize = 0;
    while (fp >= delta) {
        fp *= 36;
        delta *= 36;
        const d: u8 = @intFromFloat(fp);
        frac[len] = d;
        len += 1;
        fp -= @floatFromInt(d);
        if ((fp > 0.5 or (fp == 0.5 and d & 1 == 1)) and fp + delta > 1) {
            // Round up, carrying into earlier digits.
            while (true) {
                if (len == 0) {
                    ip += 1;
                    break;
                }
                if (frac[len - 1] + 1 < 36) {
                    frac[len - 1] += 1;
                    break;
                }
                len -= 1;
            }
            break;
        }
    }

    const digit_chars = "0123456789abcdefghijklmnopqrstuvwxyz";
    var out: std.ArrayList(u8) = .initBuffer(buf);
    var int_digits: [16]u8 = undefined;
    var int_len: usize = 0;
    var int_val: u64 = @intFromFloat(ip);
    while (true) {
        int_digits[int_len] = digit_chars[int_val % 36];
        int_len += 1;
        int_val /= 36;
        if (int_val == 0) break;
    }
    while (int_len > 0) {
        int_len -= 1;
        if (int_digits[int_len] != '0') out.appendBounded(int_digits[int_len]) catch break;
    }
    for (frac[0..len]) |d| {
        if (d != 0) out.appendBounded(digit_chars[d]) catch break;
    }
    return out.items;
}

test token {
    const testing = std.testing;
    // From node: ((id / 1e15) * Math.PI).toString(36).replace(/(0+|\.)/g, "").
    const cases = [_][2][]const u8{
        .{ "1793300212862484790", "4chth4qlkes" },
        .{ "2081540935616233972", "51ncqergi6v" },
        .{ "2084460084147433766", "51wivqgusxd" },
        .{ "20", "6dq1a2xwd93" },
        .{ "1", "bhi2ay3f28n" },
        .{ "3", "ygi6wua96pp" },
        .{ "7", "28eig4mnxfp" },
        .{ "123456789012345678", "arumtis9w99" },
        .{ "999999999999999999", "2f9lc2ug9mm" },
        .{ "1600000000000000000", "3vmjqiybmlu" },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        try testing.expectEqualStrings(c[1], token(&buf, c[0]));
    }
}

test best {
    const testing = std.testing;
    const media = [_]XMedia{
        .{ .type = "photo" },
        .{ .type = "video", .video_info = .{ .variants = &.{
            .{ .content_type = "application/x-mpegURL", .url = "hls" },
            .{ .content_type = "video/mp4", .bitrate = 832000, .url = "360" },
            .{ .content_type = "video/mp4", .bitrate = 10368000, .url = "1080" },
            .{ .content_type = "video/mp4", .bitrate = 2176000, .url = "720" },
        } } },
    };
    try testing.expectEqualStrings("1080", best(&media).?.url);
    try testing.expectEqual(null, best(media[0..1]));
}

test postId {
    const testing = std.testing;
    try testing.expectEqualStrings("123", postId("/user/status/123").?);
    try testing.expectEqualStrings("456", postId("/i/web/statuses/456/photo/1").?);
    try testing.expectEqual(null, postId("/user/likes"));
}

test frameSize {
    const testing = std.testing;
    try testing.expectEqual([2]u64{ 1920, 1080 }, frameSize("https://video.twimg.com/amplify_video/1/vid/avc1/1920x1080/a.mp4").?);
    try testing.expectEqual(null, frameSize("https://video.twimg.com/tweet_video/a.mp4"));
}

test stripLinks {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqualStrings("Launch day!", try stripLinks(alloc, "Launch day! https://t.co/abc123"));
    try testing.expectEqualStrings("a b", try stripLinks(alloc, "a https://t.co/x b"));
    try testing.expectEqualStrings("plain", try stripLinks(alloc, "plain"));
}
