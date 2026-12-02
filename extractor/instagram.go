package extractor

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
	"strings"
)

// instagram handles reels and video posts (instagram.com/reel/..., /p/...,
// /<user>/reel/..., /share/...). Public posts embed the post as JSON in the
// page for logged-out visitors, with progressive MP4 URLs (H.264 + AAC, usually
// 720p). The page's DASH manifest goes up to 1080p, but only in VP9.
type instagram struct{}

func init() { register(instagram{}) }

func (instagram) Name() string { return "instagram" }

func (instagram) Match(u *url.URL) bool {
	return hostIs(u, "instagram.com", "instagr.am")
}

var (
	igPathCode = regexp.MustCompile(`/(?:p|reels?|tv)/([A-Za-z0-9_-]+)`)
	igJSON     = regexp.MustCompile(`(?s)<script type="application/json"[^>]*>(.*?)</script>`)
	// The height in a vencode_tag like "xpv_progressive.INSTAGRAM.CLIPS.C3.720.dash_baseline_1_v1".
	igTagHeight = regexp.MustCompile(`\.(\d{3,4})\.`)
)

type igPost struct {
	Code          string           `json:"code"`
	HasAudio      *bool            `json:"has_audio"`
	VideoVersions []igVideoVersion `json:"video_versions"`
	CarouselMedia []igPost         `json:"carousel_media"`
	Caption       *struct {
		Text string `json:"text"`
	} `json:"caption"`
}

type igVideoVersion struct {
	URL    string `json:"url"`
	Width  int    `json:"width"`
	Height int    `json:"height"`
}

func (instagram) Extract(ctx context.Context, c *http.Client, u *url.URL) (*Media, error) {
	// Share links (instagram.com/share/...) redirect to the post.
	code := igCode(u)
	if code == "" {
		_, final, err := fetchPage(ctx, c, u.String())
		if err != nil {
			return nil, err
		}
		if code = igCode(final); code == "" {
			return nil, errors.New("the link doesn't lead to a post")
		}
	}

	// /reels/<code>/ pages carry no post data; /p/<code>/ works for every post.
	page, final, err := fetchPage(ctx, c, "https://www.instagram.com/p/"+code+"/")
	if err != nil {
		return nil, err
	}
	if strings.HasPrefix(final.Path, "/accounts/login") {
		return nil, errors.New("instagram redirected to login: the post is private or rate-limited")
	}
	post := igFindPost(page, code)
	if post == nil {
		return nil, errors.New("no post data on the page: the post may be private, deleted or age-restricted")
	}

	item, v := igBestVideoItem(post)
	if v == nil {
		return nil, errors.New("no video in the post")
	}
	var title string
	if post.Caption != nil {
		title, _, _ = strings.Cut(post.Caption.Text, "\n")
	}
	return &Media{
		Site:    "instagram",
		ID:      code,
		Title:   strings.TrimSpace(title),
		URL:     v.URL,
		Ext:     "mp4",
		Quality: igQuality(v),
		Headers: map[string]string{"Referer": "https://www.instagram.com/"},
		NoAudio: item.HasAudio != nil && !*item.HasAudio,
	}, nil
}

func igCode(u *url.URL) string {
	// /share/reel/<token>/ holds a share token, not the post's code.
	if strings.HasPrefix(u.Path, "/share/") {
		return ""
	}
	if m := igPathCode.FindStringSubmatch(u.Path); m != nil {
		return m[1]
	}
	return ""
}

// igFindPost looks through the page's JSON blobs for the post with code. The
// page also carries the author's other posts, so matching the code matters.
func igFindPost(page, code string) *igPost {
	needle := `"code":"` + code + `"`
	for _, m := range igJSON.FindAllStringSubmatch(page, -1) {
		if !strings.Contains(m[1], needle) {
			continue
		}
		var data any
		if err := json.Unmarshal([]byte(m[1]), &data); err != nil {
			continue
		}
		if obj := igFindObject(data, code); obj != nil {
			b, err := json.Marshal(obj)
			if err != nil {
				return nil
			}
			var p igPost
			if err := json.Unmarshal(b, &p); err != nil {
				return nil
			}
			return &p
		}
	}
	return nil
}

func igFindObject(v any, code string) map[string]any {
	switch v := v.(type) {
	case map[string]any:
		if v["code"] == code {
			if _, ok := v["media_type"]; ok {
				return v
			}
		}
		for _, child := range v {
			if obj := igFindObject(child, code); obj != nil {
				return obj
			}
		}
	case []any:
		for _, child := range v {
			if obj := igFindObject(child, code); obj != nil {
				return obj
			}
		}
	}
	return nil
}

// igBestVideo returns the first (best) version of the post's video, or of the
// first video in a carousel.
func igBestVideo(p *igPost) *igVideoVersion {
	_, v := igBestVideoItem(p)
	return v
}

// igBestVideoItem is igBestVideo that also returns the post or carousel item
// the video belongs to, which carries its has_audio flag.
func igBestVideoItem(p *igPost) (*igPost, *igVideoVersion) {
	if len(p.VideoVersions) > 0 {
		return p, &p.VideoVersions[0]
	}
	for i := range p.CarouselMedia {
		if item, v := igBestVideoItem(&p.CarouselMedia[i]); v != nil {
			return item, v
		}
	}
	return nil, nil
}

// igQuality uses the version's size when the page has it, else the encoding
// tag in the URL's efg parameter (base64 JSON).
func igQuality(v *igVideoVersion) string {
	if v.Width > 0 && v.Height > 0 {
		return fmt.Sprintf("%dp", min(v.Width, v.Height))
	}
	u, err := url.Parse(v.URL)
	if err != nil {
		return "unknown"
	}
	b, err := base64.StdEncoding.DecodeString(u.Query().Get("efg"))
	if err != nil {
		return "unknown"
	}
	var efg struct {
		Tag string `json:"vencode_tag"`
	}
	if json.Unmarshal(b, &efg) != nil {
		return "unknown"
	}
	if m := igTagHeight.FindStringSubmatch(efg.Tag); m != nil {
		return m[1] + "p"
	}
	return "unknown"
}
