# rd

Download reels, shorts and videos from Facebook, Instagram, YouTube, TikTok and X with a share link.

```sh
rd https://www.facebook.com/share/r/<code>/
rd https://youtube.com/shorts/<id>
```

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/alileza/rd/main/install.sh | sh
```

This installs the latest release for macOS or Linux (Intel or ARM) into `/usr/local/bin`. It asks for `sudo` only if that directory isn't writable.

To install somewhere else, or to pin a version:

```sh
curl -fsSL https://raw.githubusercontent.com/alileza/rd/main/install.sh | RD_INSTALL_DIR="$HOME/.local/bin" sh
curl -fsSL https://raw.githubusercontent.com/alileza/rd/main/install.sh | RD_VERSION=v0.1.0 sh
```

With [Zig](https://ziglang.org) 0.17 installed, you can also build from source:

```sh
git clone https://github.com/alileza/rd && cd rd
zig build -Doptimize=ReleaseSafe
./zig-out/bin/rd -version
```

## Usage

```sh
rd <url>                  # save to the current directory as <site>-<id>.mp4
rd -o ~/Downloads <url>   # save into a directory
rd -o clip.mp4 <url>      # save to a specific file
rd -audio <url>           # save only the audio, as <site>-<id>.mp3
rd -o song.mp3 <url>      # save only the audio, as MP3
rd -o song.m4a <url>      # save only the audio, as AAC without re-encoding
rd -url <url>             # print the direct media URL(s) without downloading
rd -version
```

Audio-only downloads work on every supported site and need [ffmpeg](https://ffmpeg.org) on your `PATH`. MP3 is re-encoded at VBR quality 2 (about 190 kbps); M4A keeps the original AAC audio as is. Videos without sound (some Instagram posts, GIFs on X) stop with "has no audio track" instead of writing an empty file.

## Supported sites

| Site      | Links                                                                 |
| --------- | --------------------------------------------------------------------- |
| Facebook  | `facebook.com/share/r/…`, `/reel/…`, `/videos/…`, `watch?v=…`, `fb.watch/…` |
| YouTube   | `youtube.com/shorts/…`, `watch?v=…`, `/live/…`, `/embed/…`, `youtu.be/…` |
| TikTok    | `tiktok.com/@user/video/…`, `vm.tiktok.com/…`, `vt.tiktok.com/…`      |
| X         | `x.com/<user>/status/…`, `twitter.com/<user>/status/…`                 |
| Instagram | `instagram.com/reel/…`, `/p/…`, `/<user>/reel/…`, `/share/…`           |

Only public posts work. Facebook serves the best progressive MP4 it offers to logged-out users. The HD file is often VP9, which some players (QuickTime among them) can't play; the SD file is always H.264.

Both regular YouTube videos and Shorts work, from any of the link forms above. YouTube serves higher qualities as separate video and audio streams. With [ffmpeg](https://ffmpeg.org) on your `PATH`, rd downloads the best H.264 video (up to 1080p) and AAC audio and merges them without re-encoding. rd asks YouTube as the Apple Vision Pro app, which needs no PO token or JavaScript; if that fails, it asks as the Android app, which also offers a 360p single file you get when ffmpeg is missing. Should neither app reach a video, rd hands it to [yt-dlp](https://github.com/yt-dlp/yt-dlp) if it's on your `PATH` (with the same formats, and `-url` works too), and otherwise tells you to install it. Age-restricted, members-only and "made for kids" videos may not work. With ffmpeg, `-url` prints two lines: the video stream, then the audio stream.

On TikTok, rd picks the highest-bitrate H.264 version of the video. Photo slideshows aren't supported.

On X, rd saves the first video or GIF in the post (or in the post it quotes) at the highest bitrate offered, up to 1080p. Age-restricted and protected posts don't work.

On Instagram, rd saves the progressive H.264 version of a public reel or video post (usually 720p), or the first video in a carousel. Instagram also offers 1080p, but only as VP9, which many players can't handle. Private posts don't work, and Instagram may ask for a login if you download a lot in a short time.

## Development

rd is written in [Zig](https://ziglang.org) 0.17 and uses only the standard library. It follows the conventions of [Ghostty](https://github.com/ghostty-org/ghostty): one file per struct (`Client.zig`, `Url.zig`), `//!` doc comments at the top of each file, tests next to the code they cover, and `zig fmt`.

```sh
zig build                          # build ./zig-out/bin/rd
zig build test                     # run the unit tests (with ffmpeg on PATH, also the ffmpeg one)
zig build test -Dtest-filter=token   # run the tests whose name matches
zig fmt build.zig src              # format
```

The code is in [`src/`](src):

| File                 | What it does                                                         |
| -------------------- | -------------------------------------------------------------------- |
| `main.zig`           | The command: flags, picking the format, saving or printing URLs      |
| `extractor.zig`      | The list of sites and what they share                                |
| `extractor/*.zig`    | One file per site                                                    |
| `Client.zig`         | HTTP requests, with redirects and cookies                            |
| `download.zig`       | Ranged downloads with progress                                       |
| `ffmpeg.zig`         | Merging streams and extracting audio                                 |
| `ytdlp.zig`          | Handing videos rd can't reach to yt-dlp                              |

## Adding a site

Each site is one file in [`src/extractor/`](src/extractor) that exports a `site` and is listed in `sites` in [`src/extractor.zig`](src/extractor.zig):

```zig
pub const site: extractor.Site = .{ .name = "facebook", .match = match, .extract = extract };

fn match(url: Url) bool {
    return url.hostIs(&.{ "facebook.com", "fb.watch", "fb.com" });
}

fn extract(ctx: Ctx, url: Url) anyerror!Media {
    // Find the media; on a known failure, return ctx.fail("why", .{}).
}
```

See [`src/extractor/facebook.zig`](src/extractor/facebook.zig) for an example.

## Releasing

Pushing a `v*` tag runs the tests, cross-compiles static binaries for macOS and Linux (Intel and ARM) and publishes a GitHub release that the installer picks up:

```sh
git tag v0.3.0 && git push origin v0.3.0
```
