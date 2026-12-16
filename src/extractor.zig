//! The extractor package resolves a social media post URL into direct media
//! URLs.
//!
//! Each site lives in its own file under extractor/ and exports a `site`.
//! Adding a site means adding one file and listing it in `sites`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Client = @import("Client.zig");
const CookieJar = @import("CookieJar.zig");
const Diag = @import("Diag.zig");
const Url = @import("Url.zig");
pub const Media = @import("Media.zig");

pub const facebook = @import("extractor/facebook.zig");
pub const instagram = @import("extractor/instagram.zig");
pub const tiktok = @import("extractor/tiktok.zig");
pub const x = @import("extractor/x.zig");
pub const youtube = @import("extractor/youtube.zig");

pub const sites = [_]Site{
    facebook.site,
    instagram.site,
    tiktok.site,
    x.site,
    youtube.site,
};

/// What an extractor works with. Allocations live for the run.
pub const Ctx = struct {
    alloc: Allocator,
    client: *Client,
    diag: *Diag,

    /// Records why extraction failed; see Diag.fail.
    pub fn fail(self: Ctx, comptime fmt: []const u8, args: anytype) Diag.Error {
        return self.diag.fail(self.alloc, fmt, args);
    }
};

pub const Site = struct {
    name: []const u8,
    /// Whether the site handles `url`.
    match: *const fn (url: Url) bool,
    /// Finds the media behind `url`. Errors other than error.Reported are
    /// unexpected, e.g. network failures.
    extract: *const fn (ctx: Ctx, url: Url) anyerror!Media,
};

/// Returns the site that handles `url`, or null if none does.
pub fn find(url: Url) ?Site {
    for (sites) |s| if (s.match(url)) return s;
    return null;
}

pub const Page = struct {
    body: []const u8,
    /// The URL after redirects.
    url: Url,
};

/// GETs a page with browser-like headers.
pub fn fetchPage(ctx: Ctx, url: []const u8, jar: ?*CookieJar) !Page {
    const resp = try ctx.client.send(.{
        .url = url,
        .jar = jar,
        .headers = &.{
            .{ .name = "Accept", .value = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" },
            .{ .name = "Accept-Language", .value = "en-US,en;q=0.9" },
            .{ .name = "Sec-Fetch-Mode", .value = "navigate" },
            .{ .name = "Sec-Fetch-Dest", .value = "document" },
            .{ .name = "Sec-Fetch-Site", .value = "none" },
        },
    });
    defer resp.deinit();
    if (resp.status != .ok) return ctx.fail("GET {s}: {s}", .{ url, resp.statusText(ctx.alloc) });
    return .{ .body = try resp.body(ctx.alloc), .url = resp.url };
}

/// Parses JSON into T, ignoring fields T doesn't have and taking the last of
/// repeated ones, as Go's encoding/json does.
pub fn parseJson(comptime T: type, alloc: Allocator, s: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, alloc, s, json_options);
}

pub const json_options: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .duplicate_field_behavior = .use_last,
    .allocate = .alloc_always,
};

test find {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "https://www.facebook.com/share/r/abc/", "facebook" },
        .{ "fb.watch/abc", "facebook" },
        .{ "https://youtu.be/dQw4w9WgXcQ", "youtube" },
        .{ "https://vm.tiktok.com/ZMabc/", "tiktok" },
        .{ "https://twitter.com/a/status/1", "x" },
        .{ "https://www.instagram.com/reel/abc/", "instagram" },
        .{ "https://example.com/video", null },
    };
    for (cases) |c| {
        const site = find(try Url.parse(alloc, c[0]));
        if (c[1]) |want| {
            try testing.expectEqualStrings(want, site.?.name);
        } else {
            try testing.expectEqual(null, site);
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}
