//! CookieJar keeps the cookies a site sets so rd can send them back, as a
//! browser would. It handles what rd needs: host and domain cookies and their
//! removal. Paths are ignored, and cookies live for the run.
const CookieJar = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

cookies: std.ArrayList(Cookie) = .empty,

const Cookie = struct {
    name: []const u8,
    value: []const u8,
    /// Lower-cased, without a leading dot.
    domain: []const u8,
    /// Set when the cookie had no Domain attribute: it then goes only to
    /// the host that set it, not to its subdomains.
    host_only: bool,
};

/// Records a Set-Cookie header that `host` sent.
pub fn update(self: *CookieJar, alloc: Allocator, host: []const u8, set_cookie: []const u8) Allocator.Error!void {
    var parts = std.mem.splitScalar(u8, set_cookie, ';');
    const pair = parts.first();
    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return;
    const name = std.mem.trim(u8, pair[0..eq], " \t");
    if (name.len == 0) return;

    var cookie: Cookie = .{
        .name = try alloc.dupe(u8, name),
        .value = try alloc.dupe(u8, std.mem.trim(u8, pair[eq + 1 ..], " \t\"")),
        .domain = host,
        .host_only = true,
    };
    var expired = false;
    while (parts.next()) |attr| {
        const a = std.mem.trim(u8, attr, " \t");
        const a_eq = std.mem.indexOfScalar(u8, a, '=') orelse continue;
        const key = a[0..a_eq];
        const val = std.mem.trim(u8, a[a_eq + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(key, "domain")) {
            const d = try std.ascii.allocLowerString(alloc, std.mem.trimStart(u8, val, "."));
            // A site can only set cookies for itself or a parent domain.
            if (d.len == 0 or !domainMatch(host, d)) return;
            cookie.domain = d;
            cookie.host_only = false;
        } else if (std.ascii.eqlIgnoreCase(key, "max-age")) {
            const age = std.fmt.parseInt(i64, val, 10) catch continue;
            expired = age <= 0;
        }
    }
    if (cookie.host_only) cookie.domain = try alloc.dupe(u8, host);

    for (self.cookies.items, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, cookie.name) and
            std.mem.eql(u8, c.domain, cookie.domain) and
            c.host_only == cookie.host_only)
        {
            _ = self.cookies.orderedRemove(i);
            break;
        }
    }
    if (!expired) try self.cookies.append(alloc, cookie);
}

/// Returns the Cookie header value to send to `host`, or null if the jar
/// holds none for it.
pub fn header(self: CookieJar, alloc: Allocator, host: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (self.cookies.items) |c| {
        const match = if (c.host_only) std.mem.eql(u8, host, c.domain) else domainMatch(host, c.domain);
        if (!match) continue;
        if (out.items.len > 0) try out.appendSlice(alloc, "; ");
        try out.print(alloc, "{s}={s}", .{ c.name, c.value });
    }
    return if (out.items.len > 0) out.items else null;
}

fn domainMatch(host: []const u8, domain: []const u8) bool {
    if (std.mem.eql(u8, host, domain)) return true;
    return host.len > domain.len and
        std.mem.endsWith(u8, host, domain) and
        host[host.len - domain.len - 1] == '.';
}

test CookieJar {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var jar: CookieJar = .{};
    try jar.update(alloc, "www.tiktok.com", "ttwid=abc; Domain=.tiktok.com; Path=/; Secure");
    try jar.update(alloc, "www.tiktok.com", "host=1; Path=/");
    try jar.update(alloc, "www.tiktok.com", "evil=1; Domain=example.com");
    try jar.update(alloc, "www.tiktok.com", "gone=1; Domain=tiktok.com");
    try jar.update(alloc, "www.tiktok.com", "gone=; Domain=tiktok.com; Max-Age=0");
    try jar.update(alloc, "www.tiktok.com", "ttwid=new; Domain=tiktok.com");

    try testing.expectEqualStrings("host=1; ttwid=new", (try jar.header(alloc, "www.tiktok.com")).?);
    try testing.expectEqualStrings("ttwid=new", (try jar.header(alloc, "v16-webapp-prime.tiktok.com")).?);
    try testing.expectEqual(null, try jar.header(alloc, "example.com"));
}
