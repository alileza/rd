//! Media is what an extractor finds behind a share link: where to download
//! the video (or why rd can't) and how to describe it.
const Media = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

site: []const u8,
id: []const u8,
title: []const u8 = "",

/// A single file with both video and audio, in format `ext`.
url: ?[]const u8 = null,
ext: []const u8 = "mp4",
quality: []const u8 = "",

/// Separate video-only and audio-only MP4 streams. `video_url` is set,
/// always together with `audio_url`, when it beats the quality of `url`;
/// muxing the two needs ffmpeg, and `url` is the fallback without it.
/// `audio_url` alone is set when the site has an audio stream, which is all
/// an audio-only download needs. Either `url` or `video_url` is set, unless
/// `unreachable_reason` is.
video_url: ?[]const u8 = null,
video_quality: []const u8 = "",
audio_url: ?[]const u8 = null,

/// Headers to send when downloading any of the URLs (e.g. Referer).
headers: []const std.http.Header = &.{},

/// Tells the user why the video is in a lower quality than they might expect.
note: ?[]const u8 = null,

/// Set when the site says the video has no sound, so an audio-only download
/// can fail early with a clear message.
no_audio: bool = false,

/// Says why rd can't download the media itself even though the site serves
/// it. No URLs are set then; rd hands such links to yt-dlp.
unreachable_reason: ?[]const u8 = null,

/// The default local file name for the media saved as `ext`.
pub fn filename(self: Media, alloc: Allocator, ext: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}-{s}.{s}", .{ self.site, self.id, ext });
}

test filename {
    const testing = std.testing;
    const m: Media = .{ .site = "youtube", .id = "dQw4w9WgXcQ" };
    const name = try m.filename(testing.allocator, "mp3");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("youtube-dQw4w9WgXcQ.mp3", name);
}
