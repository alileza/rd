// rd downloads a video, reel or short from a share URL into the current
// directory, or just its audio with -audio.
//
//	rd https://www.facebook.com/share/r/<code>/
//	rd -o ~/Downloads https://www.youtube.com/shorts/<id>
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/alileza/rd/extractor"
)

// version is set with -ldflags "-X main.version=..." in release builds.
var version = "dev"

func main() {
	out := flag.String("o", ".", "output directory, or a file path ending in .mp4, .mp3 or .m4a")
	audio := flag.Bool("audio", false, "save only the audio, as MP3 unless -o ends in .m4a (needs ffmpeg)")
	printURL := flag.Bool("url", false, "print the direct media URL instead of downloading")
	showVersion := flag.Bool("version", false, "print the version and exit")
	flag.Usage = func() {
		fmt.Fprintf(os.Stderr, "usage: rd [-o dir|file] [-audio] [-url] <url>\n\n")
		flag.PrintDefaults()
	}
	flag.Parse()
	if *showVersion {
		fmt.Println("rd", version)
		return
	}
	if flag.NArg() != 1 {
		flag.Usage()
		os.Exit(2)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()

	if err := run(ctx, flag.Arg(0), *out, *audio, *printURL); err != nil {
		fmt.Fprintln(os.Stderr, "rd:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, rawURL, out string, audioOnly, printURL bool) error {
	// -o names a file when it has an extension and isn't an existing directory.
	// The file's extension picks the format.
	format, toFile := "mp4", false
	if audioOnly {
		format = "mp3"
	}
	if st, err := os.Stat(out); !(err == nil && st.IsDir()) && filepath.Ext(out) != "" {
		toFile = true
		switch ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(out), ".")); {
		case ext == "mp3" || ext == "m4a":
			format = ext
		case ext == "mp4" && audioOnly:
			return fmt.Errorf("-audio can't save to %s: use .mp3 or .m4a", out)
		case ext != "mp4":
			return fmt.Errorf("can't save to %s: use .mp4 for video, or .mp3 or .m4a for audio", out)
		}
	}
	audio := format != "mp4"

	ffmpeg, _ := exec.LookPath("ffmpeg")
	if audio && ffmpeg == "" && !printURL {
		return fmt.Errorf("saving %s needs ffmpeg; install it and retry", strings.ToUpper(format))
	}

	ex, u, err := extractor.Find(rawURL)
	if err != nil {
		return err
	}

	c := extractor.NewClient()
	m, err := ex.Extract(ctx, c, u)
	if err != nil {
		return fmt.Errorf("%s: %w", ex.Name(), err)
	}

	dest := out
	if !toFile {
		dest = filepath.Join(out, m.Filename(format))
	}

	if m.Unreachable != "" {
		return handOff(ctx, rawURL, m, dest, format, ffmpeg != "", printURL)
	}

	if audio && m.NoAudio && !printURL {
		return fmt.Errorf("this %s video has no audio track", m.Site)
	}

	// For video, prefer the split streams when ffmpeg can mux them, else the
	// single file.
	split := !audio && m.VideoURL != "" && (ffmpeg != "" || m.URL == "")
	if split && ffmpeg == "" && !printURL {
		return fmt.Errorf("%s only serves this video as separate video and audio streams; install ffmpeg to merge them", m.Site)
	}

	if printURL {
		switch {
		case audio && m.AudioURL != "":
			fmt.Println(m.AudioURL)
		case split:
			fmt.Println(m.VideoURL)
			fmt.Println(m.AudioURL)
		default:
			fmt.Println(m.URL)
		}
		return nil
	}

	if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
		return err
	}

	quality := m.Quality
	switch {
	case audio:
		quality = format
	case split:
		quality = m.VideoQuality
	}
	if m.Title != "" {
		fmt.Fprintf(os.Stderr, "%s %s (%s): %s\n", m.Site, m.ID, quality, m.Title)
	} else {
		fmt.Fprintf(os.Stderr, "%s %s (%s)\n", m.Site, m.ID, quality)
	}
	if m.Note != "" && !audio {
		fmt.Fprintf(os.Stderr, "  %s\n", m.Note)
	}
	if !audio && m.VideoURL != "" && !split {
		fmt.Fprintf(os.Stderr, "  install ffmpeg to get %s instead\n", m.VideoQuality)
	}

	switch {
	case audio:
		// Take the audio stream when there is one, else pull it out of the video.
		in := input{"audio", m.AudioURL}
		if in.url == "" {
			in = input{"video", m.URL}
		}
		codec := []string{"-c:a", "copy", "-movflags", "+faststart", "-f", "ipod"}
		if format == "mp3" {
			codec = []string{"-c:a", "libmp3lame", "-q:a", "2", "-f", "mp3"}
		}
		err = convert(ctx, ffmpeg, m.Headers, dest, []input{in}, append([]string{"-map", "0:a:0"}, codec...)...)
	case split:
		err = convert(ctx, ffmpeg, m.Headers, dest, []input{{"video", m.VideoURL}, {"audio", m.AudioURL}},
			"-map", "0:v:0", "-map", "1:a:0", "-c", "copy", "-movflags", "+faststart", "-f", "mp4")
	default:
		err = download(ctx, m.URL, m.Headers, dest, "")
	}
	if err != nil {
		return err
	}
	fmt.Println(dest)
	return nil
}

// handOff has yt-dlp download m, which rd can't reach itself, to dest in
// format, or print its media URLs.
func handOff(ctx context.Context, rawURL string, m *extractor.Media, dest, format string, ffmpeg, printURL bool) error {
	ytdlp, err := exec.LookPath("yt-dlp")
	if err != nil {
		return fmt.Errorf("%s: %s; install yt-dlp (https://github.com/yt-dlp/yt-dlp) and rd will hand it such videos", m.Site, m.Unreachable)
	}
	final, args := ytdlpArgs(rawURL, dest, format, ffmpeg, printURL)
	cmd := exec.CommandContext(ctx, ytdlp, args...)
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	if !printURL {
		if m.Title != "" {
			fmt.Fprintf(os.Stderr, "%s %s: %s\n", m.Site, m.ID, m.Title)
		} else {
			fmt.Fprintf(os.Stderr, "%s %s\n", m.Site, m.ID)
		}
		fmt.Fprintf(os.Stderr, "  %s, so yt-dlp downloads it\n", m.Unreachable)
		// yt-dlp writes its progress to stdout; rd's stdout is the saved path.
		cmd.Stdout = os.Stderr
	}
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("yt-dlp: %w", err)
	}
	if !printURL {
		fmt.Println(final)
	}
	return nil
}

// ytdlpArgs returns the yt-dlp arguments that save rawURL the way rd would:
// H.264 + AAC video, or MP3 or M4A audio. dest gives the file name; yt-dlp
// writes it with a lower-case extension, so final is the path it ends up at.
// With printURL, yt-dlp prints the media URL(s) instead, like rd -url.
func ytdlpArgs(rawURL, dest, format string, ffmpeg, printURL bool) (final string, args []string) {
	args = []string{"--no-playlist"}
	switch {
	case format == "mp3":
		args = append(args, "-f", "ba[acodec^=mp4a]/ba", "-x", "--audio-format", "mp3", "--audio-quality", "2")
	case format == "m4a":
		args = append(args, "-f", "ba[acodec^=mp4a]", "-x", "--audio-format", "m4a")
	case ffmpeg:
		args = append(args, "-f", "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4]", "--merge-output-format", "mp4")
	default:
		// Merging separate streams needs ffmpeg.
		args = append(args, "-f", "b[ext=mp4]")
	}
	base := strings.TrimSuffix(dest, filepath.Ext(dest))
	final = base + "." + format
	if printURL {
		args = append(args, "--get-url")
	} else {
		// -o is a template: escape % and let yt-dlp fill in the extension, which
		// changes as it merges or converts.
		args = append(args, "--quiet", "--progress", "-o", strings.ReplaceAll(base, "%", "%%")+".%(ext)s")
	}
	return final, append(args, "--", rawURL)
}

type input struct{ label, url string }

var errNoAudio = errors.New("this video has no audio track")

// convert downloads inputs next to dest, then has ffmpeg write dest from them
// with args placed between the inputs and the output.
func convert(ctx context.Context, ffmpeg string, headers map[string]string, dest string, inputs []input, args ...string) error {
	ffargs := []string{"-nostdin", "-loglevel", "error", "-y"}
	for _, in := range inputs {
		file := dest + "." + in.label
		defer os.Remove(file)
		if err := download(ctx, in.url, headers, file, in.label); err != nil {
			return err
		}
		ffargs = append(ffargs, "-i", file)
	}

	part := dest + ".part"
	var stderr strings.Builder
	cmd := exec.CommandContext(ctx, ffmpeg, append(append(ffargs, args...), part)...)
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		os.Remove(part)
		// "-map 0:a:0" matches nothing when the input has no audio stream.
		if strings.Contains(stderr.String(), "matches no streams") {
			return errNoAudio
		}
		os.Stderr.WriteString(stderr.String())
		return fmt.Errorf("ffmpeg: %w", err)
	}
	return os.Rename(part, dest)
}

// chunkSize is the size of each ranged request. YouTube throttles unranged
// downloads of its separate video and audio streams to about playback speed.
const chunkSize = 10 << 20

// download streams url into dest via a .part file so an interrupted download
// never leaves a truncated file under the final name.
func download(ctx context.Context, url string, headers map[string]string, dest, label string) error {
	part := dest + ".part"
	f, err := os.Create(part)
	if err != nil {
		return err
	}
	pw := &progress{label: label, total: -1, start: time.Now()}
	err = fetch(ctx, url, headers, io.MultiWriter(f, pw), pw)
	pw.done()
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		os.Remove(part)
		return fmt.Errorf("download: %w", err)
	}
	return os.Rename(part, dest)
}

// fetch writes url to w in chunkSize ranges. Servers that ignore Range send
// the whole file in the first response, which is fine too.
func fetch(ctx context.Context, url string, headers map[string]string, w io.Writer, pw *progress) error {
	for off := int64(0); ; {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
		if err != nil {
			return err
		}
		req.Header.Set("User-Agent", extractor.UserAgent)
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", off, off+chunkSize-1))

		// No client timeout: large files can legitimately take a while. Ctrl-C cancels.
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			return err
		}
		switch {
		case resp.StatusCode == http.StatusOK && off == 0:
			pw.total = resp.ContentLength
			_, err = io.Copy(w, resp.Body)
			resp.Body.Close()
			return err
		case resp.StatusCode == http.StatusRequestedRangeNotSatisfiable && off > 0:
			// The size was an exact multiple of chunkSize and unknown up front.
			resp.Body.Close()
			return nil
		case resp.StatusCode != http.StatusPartialContent:
			resp.Body.Close()
			return errors.New(resp.Status)
		}

		pw.total = rangeTotal(resp.Header.Get("Content-Range"))
		n, err := io.Copy(w, resp.Body)
		resp.Body.Close()
		if err != nil {
			return err
		}
		off += n
		if n == 0 || (pw.total >= 0 && off >= pw.total) || (pw.total < 0 && n < chunkSize) {
			return nil
		}
	}
}

// rangeTotal returns the full size from a "bytes 0-99/1234" Content-Range, or
// -1 if the server didn't say.
func rangeTotal(cr string) int64 {
	_, total, ok := strings.Cut(cr, "/")
	if !ok {
		return -1
	}
	n, err := strconv.ParseInt(total, 10, 64)
	if err != nil {
		return -1
	}
	return n
}

type progress struct {
	label    string
	total, n int64
	start    time.Time
	last     time.Time
}

func (p *progress) Write(b []byte) (int, error) {
	p.n += int64(len(b))
	if time.Since(p.last) > 100*time.Millisecond {
		p.last = time.Now()
		p.print()
	}
	return len(b), nil
}

func (p *progress) print() {
	const mb = 1 << 20
	fmt.Fprint(os.Stderr, "\r  ")
	if p.label != "" {
		fmt.Fprintf(os.Stderr, "%s ", p.label)
	}
	if p.total > 0 {
		fmt.Fprintf(os.Stderr, "%5.1f%%  %.1f / %.1f MB", float64(p.n)*100/float64(p.total), float64(p.n)/mb, float64(p.total)/mb)
	} else {
		fmt.Fprintf(os.Stderr, "%.1f MB", float64(p.n)/mb)
	}
}

func (p *progress) done() {
	p.print()
	fmt.Fprintf(os.Stderr, "  in %s\n", time.Since(p.start).Round(100*time.Millisecond))
}
