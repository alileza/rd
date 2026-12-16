//! Command-line parsing. rd's flags follow Go's flag package, which rd was
//! first written with: one or two dashes, "-o value" or "-o=value", flags
//! before the URL, and "--" to end them.
const std = @import("std");

/// The usage text, laid out like Go's flag.PrintDefaults.
pub const usage = "usage: rd [-o dir|file] [-audio] [-url] <url>\n" ++
    "\n" ++
    "  -audio\n" ++
    "    \tsave only the audio, as MP3 unless -o ends in .m4a (needs ffmpeg)\n" ++
    "  -o string\n" ++
    "    \toutput directory, or a file path ending in .mp4, .mp3 or .m4a (default \".\")\n" ++
    "  -url\n" ++
    "    \tprint the direct media URL instead of downloading\n" ++
    "  -version\n" ++
    "    \tprint the version and exit\n";

pub const Args = struct {
    out: []const u8 = ".",
    audio: bool = false,
    url: bool = false,
    version: bool = false,
    /// What isn't a flag: the URL, if the user gave exactly one.
    positional: []const []const u8 = &.{},
};

pub const Result = union(enum) {
    args: Args,
    /// -h or -help: print the usage and exit successfully.
    help,
    /// A bad flag: print the message and the usage, and exit with status 2.
    invalid: []const u8,
};

/// Parses `argv` without the program name. Messages in the result point
/// into `buf` or `argv`.
pub fn parse(argv: []const []const u8, buf: []u8) Result {
    var args: Args = .{};
    var i: usize = 0;
    while (i < argv.len) {
        const s = argv[i];
        if (s.len < 2 or s[0] != '-') break;
        i += 1;
        if (std.mem.eql(u8, s, "--")) break;

        const dashes: usize = if (s[1] == '-') 2 else 1;
        const flag = s[dashes..];
        if (flag.len == 0 or flag[0] == '-' or flag[0] == '=') {
            return .{ .invalid = msg(buf, "bad flag syntax: {s}", .{s}) };
        }
        const eq = std.mem.indexOfScalar(u8, flag, '=');
        const name = flag[0 .. eq orelse flag.len];
        const value: ?[]const u8 = if (eq) |e| flag[e + 1 ..] else null;

        if (std.mem.eql(u8, name, "o")) {
            if (value) |v| {
                args.out = v;
            } else if (i < argv.len) {
                args.out = argv[i];
                i += 1;
            } else {
                return .{ .invalid = msg(buf, "flag needs an argument: -{s}", .{name}) };
            }
            continue;
        }

        const target: *bool = if (std.mem.eql(u8, name, "audio"))
            &args.audio
        else if (std.mem.eql(u8, name, "url"))
            &args.url
        else if (std.mem.eql(u8, name, "version"))
            &args.version
        else if (std.mem.eql(u8, name, "h") or std.mem.eql(u8, name, "help"))
            return .help
        else
            return .{ .invalid = msg(buf, "flag provided but not defined: -{s}", .{name}) };
        target.* = if (value) |v| parseBool(v) orelse
            return .{ .invalid = msg(buf, "invalid boolean value \"{s}\" for -{s}: parse error", .{ v, name }) } else true;
    }
    args.positional = argv[i..];
    return .{ .args = args };
}

fn msg(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "bad flag";
}

/// Accepts the spellings Go's strconv.ParseBool does.
fn parseBool(s: []const u8) ?bool {
    const yes = [_][]const u8{ "1", "t", "T", "TRUE", "true", "True" };
    const no = [_][]const u8{ "0", "f", "F", "FALSE", "false", "False" };
    for (yes) |y| if (std.mem.eql(u8, s, y)) return true;
    for (no) |n| if (std.mem.eql(u8, s, n)) return false;
    return null;
}

test parse {
    const testing = std.testing;
    var buf: [256]u8 = undefined;

    const a = parse(&.{ "-o", "~/Downloads", "--audio", "-url=true", "https://youtu.be/x" }, &buf).args;
    try testing.expectEqualStrings("~/Downloads", a.out);
    try testing.expect(a.audio and a.url and !a.version);
    try testing.expectEqual(1, a.positional.len);

    const b = parse(&.{ "-o=clip.mp4", "--", "-not-a-flag" }, &buf).args;
    try testing.expectEqualStrings("clip.mp4", b.out);
    try testing.expectEqualStrings("-not-a-flag", b.positional[0]);

    // Flags stop at the first argument that isn't one.
    const c = parse(&.{ "https://youtu.be/x", "-audio" }, &buf).args;
    try testing.expect(!c.audio);
    try testing.expectEqual(2, c.positional.len);

    try testing.expectEqual(.help, parse(&.{"-h"}, &buf));
    try testing.expectEqualStrings("flag provided but not defined: -x", parse(&.{"-x"}, &buf).invalid);
    try testing.expectEqualStrings("flag needs an argument: -o", parse(&.{"-o"}, &buf).invalid);
    try testing.expectEqualStrings("bad flag syntax: ---o", parse(&.{"---o"}, &buf).invalid);
    try testing.expectEqualStrings("invalid boolean value \"yes\" for -audio: parse error", parse(&.{"-audio=yes"}, &buf).invalid);
    try testing.expect(!parse(&.{"-audio=false"}, &buf).args.audio);
}
