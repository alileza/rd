package extractor

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"net/url"
	"regexp"
	"strings"
)

// youtube handles videos and Shorts (youtube.com/watch?v=..., /shorts/...,
// /live/..., /embed/..., youtu.be/...). It asks the InnerTube player API as the
// Apple Vision Pro app, whose stream URLs need no signature deciphering, PO
// token or JavaScript, then as the Android app if that fails. These are the
// clients yt-dlp uses when it has no JavaScript runtime.
//
// Higher qualities come as separate H.264 video and AAC audio streams, in
// Media.VideoURL and AudioURL. The Android app also gets a 360p progressive
// (video + audio) stream; the Vision Pro app gets none.
type youtube struct{}

func init() { register(youtube{}) }

func (youtube) Name() string { return "youtube" }

func (youtube) Match(u *url.URL) bool {
	return hostIs(u, "youtube.com", "youtu.be", "youtube-nocookie.com")
}

const ytPlayerURL = "https://www.youtube.com/youtubei/v1/player?prettyPrint=false"

// ytClient is an InnerTube client rd poses as: the context.client fields of
// the player request, and its X-YouTube-Client-Name number.
type ytClient struct {
	id      string
	context map[string]any
}

// ytClients are tried in order, as in yt-dlp's INNERTUBE_CLIENTS.
var ytClients = []ytClient{
	{"101", map[string]any{
		"clientName":    "VISIONOS",
		"clientVersion": "1.02",
		"deviceMake":    "Apple",
		"deviceModel":   "RealityDevice17,1",
		"userAgent":     "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
		"osName":        "visionOS",
		"osVersion":     "26.5.23O471",
	}},
	{"3", map[string]any{
		"clientName":        "ANDROID",
		"clientVersion":     "20.10.38",
		"userAgent":         "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip",
		"androidSdkVersion": 34,
		"osName":            "Android",
		"osVersion":         "14",
	}},
}

var (
	ytID     = regexp.MustCompile(`^[A-Za-z0-9_-]{11}$`)
	ytPathID = regexp.MustCompile(`^/(?:shorts|live|embed|v|e)/([A-Za-z0-9_-]{11})`)
)

type ytPlayer struct {
	ResponseContext struct {
		VisitorData string `json:"visitorData"`
	} `json:"responseContext"`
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

	var unreachable *Media
	var firstErr error
	for i, cl := range ytClients {
		m, err := ytExtract(ctx, c, id, cl)
		switch {
		case err != nil:
			if firstErr == nil {
				firstErr = err
			}
		case m.Unreachable == "":
			// Without ffmpeg, rd needs a single file with video and audio,
			// which only some clients get. Take a later client's for that.
			for _, next := range ytClients[i+1:] {
				if m.URL != "" {
					break
				}
				if n, err := ytExtract(ctx, c, id, next); err == nil && n.URL != "" {
					m.URL, m.Quality = n.URL, n.Quality
				}
			}
			return m, nil
		case unreachable == nil:
			unreachable = m
		}
	}
	if unreachable != nil {
		return unreachable, nil
	}
	return nil, firstErr
}

// ytExtract gets id's streams as client cl.
func ytExtract(ctx context.Context, c *http.Client, id string, cl ytClient) (*Media, error) {
	p, err := ytFetchPlayer(ctx, c, id, cl, "")
	if err != nil {
		return nil, err
	}
	// Without a visitor ID, YouTube asks some clients to sign in to prove
	// they're not a bot, and hands out an ID in the same answer. Asking again
	// with it passes.
	if p.PlayabilityStatus.Status == "LOGIN_REQUIRED" && p.ResponseContext.VisitorData != "" {
		if p, err = ytFetchPlayer(ctx, c, id, cl, p.ResponseContext.VisitorData); err != nil {
			return nil, err
		}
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

	// For some clients, some videos serve only the first part of their
	// separate streams without a PO token, which rd can't make, and answer 403
	// after that. Their progressive stream still downloads in full, so fall
	// back to it when the end of a separate stream is out of reach.
	if audio != nil && ytReachesEnd(ctx, c, audio) {
		m.AudioURL = audio.URL
		if video != nil && (prog == nil || ytRes(video) > ytRes(prog)) && ytReachesEnd(ctx, c, video) {
			m.VideoURL, m.VideoQuality = video.URL, ytQuality(video)
		}
	}
	if m.URL == "" && m.VideoURL == "" {
		// Nothing to fall back to. The next client may fare better, and
		// yt-dlp, which solves YouTube's JavaScript challenges, can still get
		// these.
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

func ytFetchPlayer(ctx context.Context, c *http.Client, id string, cl ytClient, visitorData string) (*ytPlayer, error) {
	client := map[string]any{"hl": "en", "gl": "US"}
	maps.Copy(client, cl.context)
	if visitorData != "" {
		client["visitorData"] = visitorData
	}
	body, err := json.Marshal(map[string]any{
		"videoId":        id,
		"context":        map[string]any{"client": client},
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
	req.Header.Set("User-Agent", cl.context["userAgent"].(string))
	req.Header.Set("X-YouTube-Client-Name", cl.id)
	req.Header.Set("X-YouTube-Client-Version", cl.context["clientVersion"].(string))
	if visitorData != "" {
		req.Header.Set("X-Goog-Visitor-Id", visitorData)
	}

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
