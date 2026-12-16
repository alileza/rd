package extractor

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
	"strings"
)

// youtube handles videos and Shorts (youtube.com/watch?v=..., /shorts/...,
// /live/..., /embed/..., youtu.be/...). It asks the InnerTube player API as the
// Android app, whose stream URLs need no signature deciphering or PO token.
//
// The only progressive (video + audio) stream is 360p. Higher qualities come as
// separate H.264 video and AAC audio streams, in Media.VideoURL and AudioURL.
type youtube struct{}

func init() { register(youtube{}) }

func (youtube) Name() string { return "youtube" }

func (youtube) Match(u *url.URL) bool {
	return hostIs(u, "youtube.com", "youtu.be", "youtube-nocookie.com")
}

const (
	ytPlayerURL     = "https://www.youtube.com/youtubei/v1/player?prettyPrint=false"
	ytClientVersion = "20.10.38"
	ytUserAgent     = "com.google.android.youtube/" + ytClientVersion + " (Linux; U; Android 14) gzip"
)

var (
	ytID     = regexp.MustCompile(`^[A-Za-z0-9_-]{11}$`)
	ytPathID = regexp.MustCompile(`^/(?:shorts|live|embed|v|e)/([A-Za-z0-9_-]{11})`)
)

type ytPlayer struct {
	PlayabilityStatus struct {
		Status string `json:"status"`
		Reason string `json:"reason"`
	} `json:"playabilityStatus"`
	VideoDetails struct {
		Title string `json:"title"`
	} `json:"videoDetails"`
	StreamingData struct {
		Formats         []ytFormat `json:"formats"`
		AdaptiveFormats []ytFormat `json:"adaptiveFormats"`
	} `json:"streamingData"`
}

type ytFormat struct {
	Itag         int    `json:"itag"`
	URL          string `json:"url"`
	MimeType     string `json:"mimeType"`
	Bitrate      int    `json:"bitrate"`
	Width        int    `json:"width"`
	Height       int    `json:"height"`
	QualityLabel string `json:"qualityLabel"`
	// Unset on some progressive formats.
	ContentLength int64 `json:"contentLength,string"`
	// Dynamic-range-compressed audio, an alternative to the normal track.
	IsDrc bool `json:"isDrc"`
	// Set on videos with several audio languages.
	AudioTrack *struct {
		AudioIsDefault bool `json:"audioIsDefault"`
	} `json:"audioTrack"`
}

func (youtube) Extract(ctx context.Context, c *http.Client, u *url.URL) (*Media, error) {
	id := ytVideoID(u)
	if id == "" {
		return nil, errors.New("no video ID in the URL")
	}

	p, err := ytFetchPlayer(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if s := p.PlayabilityStatus; s.Status != "OK" {
		if s.Reason == "" {
			s.Reason = strings.ToLower(s.Status)
		}
		return nil, fmt.Errorf("video unavailable: %s", s.Reason)
	}

	prog, video, audio := ytPick(p.StreamingData.Formats, p.StreamingData.AdaptiveFormats)
	if prog == nil && (video == nil || audio == nil) {
		return nil, errors.New("no downloadable MP4 streams for this video")
	}
	m := &Media{Site: "youtube", ID: id, Title: p.VideoDetails.Title, Ext: "mp4"}
	if prog != nil {
		m.URL, m.Quality = prog.URL, ytQuality(prog)
	}

	// Some videos serve only the first part of their separate streams to
	// clients without a PO token, which rd can't make, and answer 403 after
	// that. Their progressive stream still downloads in full, so fall back to
	// it when the end of a separate stream is out of reach.
	if audio != nil && ytReachesEnd(ctx, c, audio) {
		m.AudioURL = audio.URL
		if video != nil && (prog == nil || ytRes(video) > ytRes(prog)) && ytReachesEnd(ctx, c, video) {
			m.VideoURL, m.VideoQuality = video.URL, ytQuality(video)
		}
	}
	if m.URL == "" && m.VideoURL == "" {
		// No progressive stream to fall back to. yt-dlp, which solves YouTube's
		// JavaScript challenges, can still get these.
		return &Media{Site: m.Site, ID: id, Title: m.Title, Ext: "mp4",
			Unreachable: "YouTube cuts off every stream of this video after the first MiB for clients without a PO token, which rd can't make"}, nil
	}
	if video != nil && prog != nil && ytRes(video) > ytRes(prog) && m.VideoURL == "" {
		m.Note = fmt.Sprintf("YouTube cuts off this video's %s stream for rd, so it's %s", ytQuality(video), m.Quality)
	}
	return m, nil
}

// ytReachesEnd reports whether the last byte of f can be downloaded.
func ytReachesEnd(ctx context.Context, c *http.Client, f *ytFormat) bool {
	if f.ContentLength <= 0 {
		return true // can't tell; let the download find out
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, f.URL, nil)
	if err != nil {
		return false
	}
	req.Header.Set("User-Agent", UserAgent)
	req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", f.ContentLength-1, f.ContentLength-1))
	resp, err := c.Do(req)
	if err != nil {
		return false
	}
	resp.Body.Close()
	return resp.StatusCode == http.StatusPartialContent
}

func ytVideoID(u *url.URL) string {
	var id string
	switch {
	case hostIs(u, "youtu.be"):
		id = strings.Trim(u.Path, "/")
	case u.Path == "/watch":
		id = u.Query().Get("v")
	default:
		if m := ytPathID.FindStringSubmatch(u.Path); m != nil {
			id = m[1]
		}
	}
	if !ytID.MatchString(id) {
		return ""
	}
	return id
}

func ytFetchPlayer(ctx context.Context, c *http.Client, id string) (*ytPlayer, error) {
	body, err := json.Marshal(map[string]any{
		"videoId": id,
		"context": map[string]any{
			"client": map[string]any{
				"clientName":        "ANDROID",
				"clientVersion":     ytClientVersion,
				"androidSdkVersion": 34,
				"osName":            "Android",
				"osVersion":         "14",
				"hl":                "en",
				"gl":                "US",
			},
		},
		"contentCheckOk": true,
		"racyCheckOk":    true,
	})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, ytPlayerURL, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", ytUserAgent)
	req.Header.Set("X-YouTube-Client-Name", "3")
	req.Header.Set("X-YouTube-Client-Version", ytClientVersion)

	resp, err := c.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("player API: %s", resp.Status)
	}
	var p ytPlayer
	if err := json.NewDecoder(resp.Body).Decode(&p); err != nil {
		return nil, fmt.Errorf("player API: %w", err)
	}
	return &p, nil
}

// ytPick returns the best progressive MP4, the best H.264 video-only stream and
// the best AAC audio stream. Any of them can be nil. H.264 + AAC is what plays
// everywhere, so VP9 and AV1 are skipped even when they go higher.
func ytPick(formats, adaptive []ytFormat) (prog, video, audio *ytFormat) {
	for i := range formats {
		f := &formats[i]
		if f.URL != "" && strings.HasPrefix(f.MimeType, "video/mp4") && (prog == nil || ytRes(f) > ytRes(prog)) {
			prog = f
		}
	}
	for i := range adaptive {
		f := &adaptive[i]
		switch {
		case f.URL == "":
		case strings.HasPrefix(f.MimeType, `video/mp4; codecs="avc1`):
			if video == nil || ytRes(f) > ytRes(video) {
				video = f
			}
		case strings.HasPrefix(f.MimeType, `audio/mp4; codecs="mp4a`):
			if f.IsDrc || (f.AudioTrack != nil && !f.AudioTrack.AudioIsDefault) {
				continue
			}
			if audio == nil || f.Bitrate > audio.Bitrate {
				audio = f
			}
		}
	}
	return prog, video, audio
}

// ytRes is the short side of the frame, so a 1080x1920 Short counts as 1080p.
func ytRes(f *ytFormat) int {
	return min(f.Width, f.Height)
}

func ytQuality(f *ytFormat) string {
	if f.QualityLabel != "" {
		return f.QualityLabel
	}
	return fmt.Sprintf("%dp", ytRes(f))
}
