//! Downloading media files, with progress on stderr.
const std = @import("std");
const Io = std.Io;
const Env = @import("Env.zig");
const os = @import("os.zig");

/// The size of each ranged request. YouTube throttles unranged downloads of
/// its separate video and audio streams to about playback speed.
pub const chunk_size = 10 << 20;

/// Downloads `url` to `dest` via a .part file, so an interrupted download
/// never leaves a truncated file under the final name. `label`, if not
/// empty, names the stream in the progress line.
pub fn download(
    env: Env,
    url: []const u8,
    headers: []const std.http.Header,
    dest: []const u8,
    label: []const u8,
) !void {
    const part = try std.fmt.allocPrintSentinel(env.alloc, "{s}.part", .{dest}, 0);
    const slot = os.deleteOnInterrupt(part);
    defer os.keep(slot);

    const cwd = Io.Dir.cwd();
    const file = cwd.createFile(env.io, part, .{}) catch |err|
        return env.fail("open {s}: {s}", .{ part, @errorName(err) });
    var buf: [64 * 1024]u8 = undefined;
    var writer = file.writer(env.io, &buf);

    var progress: Progress = .{ .env = env, .label = label, .start = .now(env.io, .awake) };
    const result = fetch(env, url, headers, &writer.interface, &progress);
    progress.done();
    const flushed = writer.interface.flush();
    file.close(env.io);

    result catch |err| {
        cwd.deleteFile(env.io, part) catch {};
        if (err == error.Reported) {
            env.diag.wrap(env.alloc, "download");
            return err;
        }
        return env.fail("download: {s}", .{@errorName(err)});
    };
    flushed catch |err| {
        cwd.deleteFile(env.io, part) catch {};
        return env.fail("write {s}: {s}", .{ part, @errorName(writer.err orelse err) });
    };
    cwd.rename(part, cwd, dest, env.io) catch |err|
        return env.fail("rename {s}: {s}", .{ part, @errorName(err) });
}

/// Writes `url` to `w` in chunk_size ranges. Servers that ignore Range send
/// the whole file in the first response, which is fine too.
fn fetch(
    env: Env,
    url: []const u8,
    headers: []const std.http.Header,
    w: *Io.Writer,
    progress: *Progress,
) !void {
    var off: u64 = 0;
    while (true) {
        var all: std.ArrayList(std.http.Header) = .empty;
        try all.appendSlice(env.alloc, headers);
        try all.append(env.alloc, .{
            .name = "Range",
            .value = try std.fmt.allocPrint(env.alloc, "bytes={d}-{d}", .{ off, off + chunk_size - 1 }),
        });

        // No timeout: large files can legitimately take a while. Ctrl-C stops.
        const resp = try env.client.send(.{ .url = url, .headers = all.items, .compressed = false });
        defer resp.deinit();
        switch (resp.status) {
            .ok => if (off == 0) {
                progress.total = resp.content_length;
                _ = try copy(resp, w, progress);
                return;
            },
            // The size was an exact multiple of chunk_size and unknown up front.
            .range_not_satisfiable => if (off > 0) return,
            .partial_content => {},
            else => {},
        }
        if (resp.status != .partial_content) return env.fail("{s}", .{resp.statusText(env.alloc)});

        progress.total = rangeTotal(resp.content_range orelse "");
        const n = try copy(resp, w, progress);
        off += n;
        if (n == 0) return;
        if (progress.total) |total| {
            if (off >= total) return;
        } else if (n < chunk_size) return;
    }
}

fn copy(resp: anytype, w: *Io.Writer, progress: *Progress) !u64 {
    const r = resp.reader();
    var buf: [64 * 1024]u8 = undefined;
    var n: u64 = 0;
    while (true) {
        const got = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return resp.res.bodyErr() orelse err,
        };
        if (got == 0) return n;
        try w.writeAll(buf[0..got]);
        n += got;
        progress.add(got);
    }
}

/// Returns the full size from a "bytes 0-99/1234" Content-Range, or null if
/// the server didn't say.
fn rangeTotal(content_range: []const u8) ?u64 {
    const slash = std.mem.indexOfScalar(u8, content_range, '/') orelse return null;
    return std.fmt.parseInt(u64, content_range[slash + 1 ..], 10) catch null;
}

const Progress = struct {
    env: Env,
    label: []const u8,
    total: ?u64 = null,
    n: u64 = 0,
    start: Io.Timestamp,
    last: ?Io.Timestamp = null,

    fn add(self: *Progress, n: usize) void {
        self.n += n;
        const now: Io.Timestamp = .now(self.env.io, .awake);
        if (self.last) |last| {
            if (last.durationTo(now).toNanoseconds() < 100 * std.time.ns_per_ms) return;
        }
        self.last = now;
        self.print();
    }

    fn print(self: Progress) void {
        const mb: f64 = 1 << 20;
        const n: f64 = @floatFromInt(self.n);
        const label_sep = if (self.label.len > 0) " " else "";
        if (self.total) |total| if (total > 0) {
            const t: f64 = @floatFromInt(total);
            self.env.log("\r  {s}{s}{d:>5.1}%  {d:.1} / {d:.1} MB", .{ self.label, label_sep, n * 100 / t, n / mb, t / mb });
            return;
        };
        self.env.log("\r  {s}{s}{d:.1} MB", .{ self.label, label_sep, n / mb });
    }

    fn done(self: Progress) void {
        self.print();
        var buf: [32]u8 = undefined;
        const ns = self.start.untilNow(self.env.io, .awake).toNanoseconds();
        self.env.log("  in {s}\n", .{formatDuration(&buf, @intCast(@max(ns, 0)))});
    }
};

/// Formats a duration rounded to 100ms the way Go's time.Duration prints
/// it: "0s", "200ms", "1.5s", "2m3.1s", "1h0m5s".
fn formatDuration(buf: []u8, ns: u64) []const u8 {
    const tenths = (ns + 50 * std.time.ns_per_ms) / (100 * std.time.ns_per_ms);
    if (tenths == 0) return "0s";
    if (tenths < 10) return std.fmt.bufPrint(buf, "{d}ms", .{tenths * 100}) catch unreachable;
    const h = tenths / 36000;
    const m = tenths / 600 % 60;
    const s = tenths / 10 % 60;
    const t = tenths % 10;
    var w: Io.Writer = .fixed(buf);
    if (h > 0) w.print("{d}h", .{h}) catch unreachable;
    if (h > 0 or m > 0) w.print("{d}m", .{m}) catch unreachable;
    if (t > 0) w.print("{d}.{d}s", .{ s, t }) catch unreachable else w.print("{d}s", .{s}) catch unreachable;
    return w.buffered();
}

test rangeTotal {
    const testing = std.testing;
    try testing.expectEqual(1234, rangeTotal("bytes 0-99/1234").?);
    try testing.expectEqual(null, rangeTotal("bytes 0-99/*"));
    try testing.expectEqual(null, rangeTotal(""));
}

test formatDuration {
    const testing = std.testing;
    var buf: [32]u8 = undefined;
    const ms = std.time.ns_per_ms;
    try testing.expectEqualStrings("0s", formatDuration(&buf, 20 * ms));
    try testing.expectEqualStrings("200ms", formatDuration(&buf, 210 * ms));
    try testing.expectEqualStrings("1s", formatDuration(&buf, 1001 * ms));
    try testing.expectEqualStrings("1.5s", formatDuration(&buf, 1460 * ms));
    try testing.expectEqualStrings("2m3.1s", formatDuration(&buf, 123100 * ms));
    try testing.expectEqualStrings("1h0m5s", formatDuration(&buf, 3605000 * ms));
}
