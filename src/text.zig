//! Small text helpers for picking values out of web pages. rd matches a
//! handful of fixed patterns, so they are written out by hand instead of
//! pulling in a regex engine.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Returns `s` up to its first newline.
pub fn firstLine(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
}

/// Returns the text between `prefix` and the next `suffix` after it, for the
/// first `prefix` in `s` that has one.
pub fn between(s: []const u8, prefix: []const u8, suffix: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, s, prefix) orelse return null) + prefix.len;
    const end = std.mem.indexOfPos(u8, s, start, suffix) orelse return null;
    return s[start..end];
}

/// Returns the length of the run of ASCII digits at the start of `s`.
pub fn digits(s: []const u8) usize {
    for (s, 0..) |c, i| if (!std.ascii.isDigit(c)) return i;
    return s.len;
}

/// Iterates over the bodies of `<script ...>` elements whose opening tag
/// starts with `open`, e.g. `<script type="application/json"`.
pub const ScriptIterator = struct {
    s: []const u8,
    open: []const u8,
    pos: usize = 0,

    pub fn next(self: *ScriptIterator) ?[]const u8 {
        while (std.mem.indexOfPos(u8, self.s, self.pos, self.open)) |start| {
            const tag_end = std.mem.indexOfAnyPos(u8, self.s, start + self.open.len, ">") orelse return null;
            const body_end = std.mem.indexOfPos(u8, self.s, tag_end + 1, "</script>") orelse return null;
            self.pos = body_end + "</script>".len;
            return self.s[tag_end + 1 .. body_end];
        }
        return null;
    }
};

/// Decodes the JSON string literal at the start of `s`, after any space.
/// Returns null when the value there isn't a string, e.g. null.
pub fn jsonString(alloc: Allocator, s: []const u8) Allocator.Error!?[]const u8 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    if (i == s.len or s[i] != '"') return null;
    i += 1;

    var out: std.ArrayList(u8) = .empty;
    while (i < s.len) {
        const c = s[i];
        switch (c) {
            '"' => return out.items,
            '\\' => {
                if (i + 1 >= s.len) return null;
                const e = s[i + 1];
                i += 2;
                switch (e) {
                    '"', '\\', '/' => try out.append(alloc, e),
                    'b' => try out.append(alloc, 0x08),
                    'f' => try out.append(alloc, 0x0c),
                    'n' => try out.append(alloc, '\n'),
                    'r' => try out.append(alloc, '\r'),
                    't' => try out.append(alloc, '\t'),
                    'u' => {
                        const unit = hex4(s, i) orelse return null;
                        i += 4;
                        var cp: u21 = unit;
                        if (std.unicode.utf16IsHighSurrogate(unit)) {
                            const low = if (i + 6 <= s.len and s[i] == '\\' and s[i + 1] == 'u') hex4(s, i + 2) else null;
                            if (low != null and std.unicode.utf16IsLowSurrogate(low.?)) {
                                cp = std.unicode.utf16DecodeSurrogatePair(&.{ unit, low.? }) catch
                                    std.unicode.replacement_character;
                                i += 6;
                            } else {
                                cp = std.unicode.replacement_character;
                            }
                        } else if (std.unicode.utf16IsLowSurrogate(unit)) {
                            cp = std.unicode.replacement_character;
                        }
                        try appendCodepoint(alloc, &out, cp);
                    },
                    else => return null,
                }
            },
            else => {
                if (c < 0x20) return null;
                try out.append(alloc, c);
                i += 1;
            },
        }
    }
    return null;
}

fn hex4(s: []const u8, i: usize) ?u16 {
    if (i + 4 > s.len) return null;
    return std.fmt.parseInt(u16, s[i .. i + 4], 16) catch null;
}

fn appendCodepoint(alloc: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch std.unicode.utf8Encode(std.unicode.replacement_character, &buf) catch unreachable;
    try out.appendSlice(alloc, buf[0..n]);
}

/// Decodes HTML character references (&amp;, &#39;, &#x1F600; and the
/// common named ones) in text taken from a page's markup.
pub fn htmlUnescape(alloc: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    const named = std.StaticStringMap([]const u8).initComptime(.{
        .{ "amp", "&" },   .{ "lt", "<" },   .{ "gt", ">" },
        .{ "quot", "\"" }, .{ "apos", "'" }, .{ "nbsp", "\u{a0}" },
        .{ "#39", "'" },
        .{ "hellip", "…" },
        .{ "mdash", "—" },
        .{ "ndash", "–" },
        .{ "rsquo", "’" },
        .{ "lsquo", "‘" },
        .{ "rdquo", "”" },
        .{ "ldquo", "“" },
        .{ "copy", "©" },
    });

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, ';')) |semi| if (semi - i <= 10) {
                const ref = s[i + 1 .. semi];
                if (named.get(ref)) |v| {
                    try out.appendSlice(alloc, v);
                    i = semi + 1;
                    continue;
                }
                if (ref.len > 1 and ref[0] == '#') {
                    const cp = if (ref[1] == 'x' or ref[1] == 'X')
                        std.fmt.parseInt(u21, ref[2..], 16) catch null
                    else
                        std.fmt.parseInt(u21, ref[1..], 10) catch null;
                    if (cp) |c| {
                        try appendCodepoint(alloc, &out, c);
                        i = semi + 1;
                        continue;
                    }
                }
            };
        }
        try out.append(alloc, s[i]);
        i += 1;
    }
    return out.items;
}

test firstLine {
    try std.testing.expectEqualStrings("a", firstLine("a\nb"));
    try std.testing.expectEqualStrings("ab", firstLine("ab"));
}

test between {
    const testing = std.testing;
    try testing.expectEqualStrings("x", between("<a content=\"x\">", "content=\"", "\"").?);
    try testing.expectEqual(null, between("content=\"x", "content=\"", "\""));
}

test ScriptIterator {
    const testing = std.testing;
    var it: ScriptIterator = .{
        .s = "<script type=\"application/json\" data-sjs>{1}</script><script>no</script>" ++
            "<script type=\"application/json\">{2}</script>",
        .open = "<script type=\"application/json\"",
    };
    try testing.expectEqualStrings("{1}", it.next().?);
    try testing.expectEqualStrings("{2}", it.next().?);
    try testing.expectEqual(null, it.next());
}

test jsonString {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqualStrings("https://cdn/a.mp4?x=1%3D", (try jsonString(alloc, " \"https:\\/\\/cdn\\/a.mp4?x=1%3D\",")).?);
    try testing.expectEqualStrings("é😀\n", (try jsonString(alloc, "\"\\u00e9\\ud83d\\ude00\\n\"")).?);
    try testing.expectEqual(null, try jsonString(alloc, "null,"));
    try testing.expectEqual(null, try jsonString(alloc, "\"unterminated"));
}

test htmlUnescape {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqualStrings("It's \"5\" & <b> 😀", try htmlUnescape(alloc, "It&#039;s &quot;5&quot; &amp; &lt;b&gt; &#x1F600;"));
    try testing.expectEqualStrings("a & b; &unknown;", try htmlUnescape(alloc, "a & b; &unknown;"));
}
