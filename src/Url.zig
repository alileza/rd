//! Url is an absolute http(s) URL split into the parts rd looks at. The
//! fields are slices of `raw`, except `host`, which is lower-cased, and
//! `path`, which is percent-decoded.
const Url = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The full URL, without a fragment.
raw: []const u8,
scheme: []const u8,
/// The host name without port, lower-cased.
host: []const u8,
/// The decoded path, e.g. "/watch".
path: []const u8,
/// The path as it appears in the URL.
raw_path: []const u8,
/// The raw query string, without "?".
query: []const u8,

pub const ParseError = error{ InvalidUrl, OutOfMemory };

/// Parses a URL the way a user pastes it: surrounding space is ignored and a
/// missing scheme means https, so "facebook.com/reel/1" works.
pub fn parse(alloc: Allocator, text: []const u8) ParseError!Url {
    var s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len == 0) return error.InvalidUrl;
    if (schemeEnd(s) == null) s = try std.fmt.allocPrint(alloc, "https://{s}", .{s});
    if (std.mem.indexOfScalar(u8, s, '#')) |i| s = s[0..i];

    const scheme_end = schemeEnd(s).?;
    const rest = s[scheme_end + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    var authority = rest[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |i| authority = authority[i + 1 ..];
    const host = if (std.mem.startsWith(u8, authority, "["))
        authority[0 .. (std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl) + 1]
    else
        authority[0 .. std.mem.indexOfScalar(u8, authority, ':') orelse authority.len];
    if (host.len == 0) return error.InvalidUrl;
    for (host) |c| if (c <= ' ' or c == '%' or c == '\\') return error.InvalidUrl;

    const after = rest[authority_end..];
    const query_start = std.mem.indexOfScalar(u8, after, '?');
    const raw_path = after[0 .. query_start orelse after.len];
    const query = if (query_start) |i| after[i + 1 ..] else "";

    return .{
        .raw = s,
        .scheme = s[0..scheme_end],
        .host = try std.ascii.allocLowerString(alloc, host),
        .path = try percentDecode(alloc, raw_path, false),
        .raw_path = raw_path,
        .query = query,
    };
}

/// Returns the end of a "scheme://" prefix, if `s` starts with one.
fn schemeEnd(s: []const u8) ?usize {
    const i = std.mem.indexOf(u8, s, "://") orelse return null;
    if (i == 0 or !std.ascii.isAlphabetic(s[0])) return null;
    for (s[1..i]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return null;
    }
    return i;
}

/// Whether the host is one of `domains` or a subdomain of one.
pub fn hostIs(self: Url, domains: []const []const u8) bool {
    for (domains) |d| {
        if (std.mem.eql(u8, self.host, d)) return true;
        if (self.host.len > d.len and
            std.mem.endsWith(u8, self.host, d) and
            self.host[self.host.len - d.len - 1] == '.') return true;
    }
    return false;
}

/// Returns the decoded value of the first `key` parameter in the query, or
/// null if there is none.
pub fn queryGet(self: Url, alloc: Allocator, key: []const u8) Allocator.Error!?[]const u8 {
    var it = std.mem.splitScalar(u8, self.query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const k = try percentDecode(alloc, pair[0 .. eq orelse pair.len], true);
        if (!std.mem.eql(u8, k, key)) continue;
        return try percentDecode(alloc, if (eq) |i| pair[i + 1 ..] else "", true);
    }
    return null;
}

/// Resolves `location`, e.g. from a redirect, against the URL `base`.
pub fn resolve(alloc: Allocator, base: Url, location: []const u8) Allocator.Error![]const u8 {
    if (schemeEnd(location) != null) return location;
    const origin_end = base.scheme.len + 3 + (std.mem.indexOfAny(u8, base.raw[base.scheme.len + 3 ..], "/?") orelse
        base.raw.len - base.scheme.len - 3);
    const origin = base.raw[0..origin_end];
    if (std.mem.startsWith(u8, location, "//")) {
        return std.fmt.allocPrint(alloc, "{s}:{s}", .{ base.scheme, location });
    }
    if (std.mem.startsWith(u8, location, "/")) {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ origin, location });
    }
    if (std.mem.startsWith(u8, location, "?")) {
        return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ origin, base.raw_path, location });
    }
    const dir_end = (std.mem.lastIndexOfScalar(u8, base.raw_path, '/') orelse 0);
    return std.fmt.allocPrint(alloc, "{s}{s}/{s}", .{ origin, base.raw_path[0..dir_end], location });
}

/// Decodes %XX escapes, and "+" as space when `plus` is set, as in a query.
/// Invalid escapes are kept as they are.
pub fn percentDecode(alloc: Allocator, s: []const u8, plus: bool) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, s, if (plus) "%+" else "%") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '+' and plus) {
            try out.append(alloc, ' ');
        } else if (c == '%' and i + 2 < s.len and
            std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2]))
        {
            try out.append(alloc, std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch unreachable);
            i += 2;
        } else {
            try out.append(alloc, c);
        }
    }
    return out.items;
}

test parse {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const u = try parse(alloc, "  https://User@WWW.YouTube.com:443/wat%63h?v=dQw4w9WgXcQ&t=10#frag ");
    try testing.expectEqualStrings("https", u.scheme);
    try testing.expectEqualStrings("www.youtube.com", u.host);
    try testing.expectEqualStrings("/watch", u.path);
    try testing.expectEqualStrings("v=dQw4w9WgXcQ&t=10", u.query);
    try testing.expectEqualStrings("https://User@WWW.YouTube.com:443/wat%63h?v=dQw4w9WgXcQ&t=10", u.raw);

    const bare = try parse(alloc, "facebook.com/reel/1");
    try testing.expectEqualStrings("https://facebook.com/reel/1", bare.raw);
    try testing.expectEqualStrings("facebook.com", bare.host);

    const no_path = try parse(alloc, "https://youtu.be?x=1");
    try testing.expectEqualStrings("", no_path.path);
    try testing.expectEqualStrings("x=1", no_path.query);

    try testing.expectError(error.InvalidUrl, parse(alloc, ""));
    try testing.expectError(error.InvalidUrl, parse(alloc, "https:///path"));
}

test hostIs {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const u = try parse(arena.allocator(), "https://vm.tiktok.com/x");
    try testing.expect(u.hostIs(&.{ "example.com", "tiktok.com" }));
    try testing.expect(!u.hostIs(&.{"ktok.com"}));
    const evil = try parse(arena.allocator(), "https://nottiktok.com/x");
    try testing.expect(!evil.hostIs(&.{"tiktok.com"}));
}

test queryGet {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const u = try parse(alloc, "https://x.com/w?a=1&v=..%2F..%2Ftmp&q=a+b&empty");
    try testing.expectEqualStrings("../../tmp", (try u.queryGet(alloc, "v")).?);
    try testing.expectEqualStrings("a b", (try u.queryGet(alloc, "q")).?);
    try testing.expectEqualStrings("", (try u.queryGet(alloc, "empty")).?);
    try testing.expectEqual(null, try u.queryGet(alloc, "missing"));
}

test resolve {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const base = try parse(alloc, "https://www.facebook.com/watch/?v=1");
    try testing.expectEqualStrings("https://m.facebook.com/x", try resolve(alloc, base, "https://m.facebook.com/x"));
    try testing.expectEqualStrings("https://cdn.example/x", try resolve(alloc, base, "//cdn.example/x"));
    try testing.expectEqualStrings("https://www.facebook.com/login/", try resolve(alloc, base, "/login/"));
    try testing.expectEqualStrings("https://www.facebook.com/watch/next", try resolve(alloc, base, "next"));
    try testing.expectEqualStrings("https://www.facebook.com/watch/?v=2", try resolve(alloc, base, "?v=2"));
}
