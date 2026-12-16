//! Client makes rd's HTTP requests. It wraps std.http.Client to follow
//! redirects itself, so a CookieJar sees the cookies set along the way, and
//! to keep the final URL, which some extractors need.
const Client = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const CookieJar = @import("CookieJar.zig");
const Diag = @import("Diag.zig");
const Url = @import("Url.zig");

/// A desktop browser user agent; most sites serve a stripped-down or
/// login-walled page to unknown clients.
pub const user_agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36";

const max_redirects = 10;

http: std.http.Client,
/// Allocations live for the run: rd makes a handful of requests and exits.
alloc: Allocator,
diag: *Diag,

pub fn init(alloc: Allocator, io: std.Io, diag: *Diag) Client {
    return .{
        // Facebook and Instagram send response heads well over the 8 KiB
        // default.
        .http = .{ .allocator = alloc, .io = io, .read_buffer_size = 256 * 1024 },
        .alloc = alloc,
        .diag = diag,
    };
}

pub fn deinit(self: *Client) void {
    self.http.deinit();
}

pub const Request = struct {
    method: std.http.Method = .GET,
    url: []const u8,
    user_agent: []const u8 = Client.user_agent,
    headers: []const std.http.Header = &.{},
    content_type: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    jar: ?*CookieJar = null,
    /// Media downloads ask for the bytes as they are stored.
    compressed: bool = true,
};

pub const Response = struct {
    req: std.http.Client.Request,
    res: std.http.Client.Response,
    status: std.http.Status,
    /// The URL that answered, after redirects.
    url: Url,
    content_length: ?u64,
    content_range: ?[]const u8,
    transfer_buffer: [64]u8 = undefined,

    pub fn deinit(self: *Response) void {
        self.req.deinit();
    }

    /// Reads the whole body, decompressed.
    pub fn body(self: *Response, alloc: Allocator) ![]u8 {
        var decompress: std.http.Decompress = undefined;
        const buf = try alloc.alloc(u8, std.compress.flate.max_window_len);
        defer alloc.free(buf);
        const r = self.res.readerDecompressing(&self.transfer_buffer, &decompress, buf);
        return r.allocRemaining(alloc, .unlimited) catch |err| switch (err) {
            error.ReadFailed => return self.res.bodyErr() orelse err,
            else => return err,
        };
    }

    /// Returns a reader for the raw body.
    pub fn reader(self: *Response) *std.Io.Reader {
        return self.res.reader(&self.transfer_buffer);
    }

    /// Formats the status like "404 Not Found".
    pub fn statusText(self: Response, alloc: Allocator) []const u8 {
        return std.fmt.allocPrint(alloc, "{d} {s}", .{
            @backingInt(self.status),
            self.status.phrase() orelse "",
        }) catch "error";
    }
};

/// Sends `r`, following redirects, and returns the final response with its
/// head read. The caller reads the body and calls deinit.
pub fn send(self: *Client, r: Request) !*Response {
    var url = Url.parse(self.alloc, r.url) catch
        return self.diag.fail(self.alloc, "invalid URL {s}", .{r.url});
    var method = r.method;
    var payload = r.payload;
    var redirects: usize = 0;
    while (true) {
        const uri = std.Uri.parse(url.raw) catch
            return self.diag.fail(self.alloc, "invalid URL {s}", .{url.raw});

        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.appendSlice(self.alloc, r.headers);
        if (r.jar) |jar| if (try jar.header(self.alloc, url.host)) |cookie| {
            try headers.append(self.alloc, .{ .name = "Cookie", .value = cookie });
        };

        const resp = try self.alloc.create(Response);
        resp.req = try self.http.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = r.user_agent },
                .content_type = if (r.content_type) |ct| .{ .override = ct } else .default,
                .accept_encoding = if (r.compressed) .default else .omit,
            },
            .extra_headers = headers.items,
        });
        errdefer resp.req.deinit();
        if (payload) |p| {
            resp.req.transfer_encoding = .{ .content_length = p.len };
            try resp.req.sendBodyComplete(try self.alloc.dupe(u8, p));
        } else {
            try resp.req.sendBodiless();
        }
        resp.res = try resp.req.receiveHead(&.{});
        const head = resp.res.head;

        var location: ?[]const u8 = null;
        var content_range: ?[]const u8 = null;
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) {
                if (r.jar) |jar| try jar.update(self.alloc, url.host, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "location")) {
                location = try self.alloc.dupe(u8, h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-range")) {
                content_range = try self.alloc.dupe(u8, h.value);
            }
        }

        const redirect = switch (head.status) {
            .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => true,
            else => false,
        };
        if (redirect and location != null) {
            if (redirects == max_redirects) {
                return self.diag.fail(self.alloc, "GET {s}: stopped after {d} redirects", .{ r.url, max_redirects });
            }
            redirects += 1;
            if (head.status == .see_other or
                (method == .POST and (head.status == .moved_permanently or head.status == .found)))
            {
                method = .GET;
                payload = null;
            }
            const next = try Url.resolve(self.alloc, url, location.?);
            url = Url.parse(self.alloc, next) catch
                return self.diag.fail(self.alloc, "redirected to an invalid URL: {s}", .{next});
            resp.req.deinit();
            continue;
        }

        resp.status = head.status;
        resp.url = url;
        resp.content_length = head.content_length;
        resp.content_range = content_range;
        return resp;
    }
}
