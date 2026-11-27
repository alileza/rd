package extractor

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"regexp"
	"strings"
)

// tiktok handles videos (tiktok.com/@user/video/..., vm.tiktok.com/...,
// vt.tiktok.com/...). The video page embeds the post as JSON, with progressive
// MP4 URLs that only download with the cookies the page set.
type tiktok struct{}

func init() { register(tiktok{}) }

func (tiktok) Name() string { return "tiktok" }

func (tiktok) Match(u *url.URL) bool {
	return hostIs(u, "tiktok.com")
}

var (
	ttPathID = regexp.MustCompile(`/(?:video|v)/(\d+)`)
	ttData   = regexp.MustCompile(`(?s)<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__"[^>]*>(.*?)</script>`)
)

type ttItem struct {
	ID    string `json:"id"`
	Desc  string `json:"desc"`
	Video struct {
		PlayAddr    string `json:"playAddr"`
		Width       int    `json:"width"`
		Height      int    `json:"height"`
		BitrateInfo []struct {
			Bitrate   int    `json:"Bitrate"`
			CodecType string `json:"CodecType"`
			PlayAddr  struct {
				Width   int      `json:"Width"`
				Height  int      `json:"Height"`
				URLList []string `json:"UrlList"`
			} `json:"PlayAddr"`
		} `json:"bitrateInfo"`
	} `json:"video"`
}

func (tiktok) Extract(ctx context.Context, c *http.Client, u *url.URL) (*Media, error) {
	// Short links (vm./vt.tiktok.com) redirect to the video page.
	id := ttVideoID(u)
	if id == "" {
		_, final, err := fetchPage(ctx, c, u.String())
		if err != nil {
			return nil, err
		}
		if id = ttVideoID(final); id == "" {
			return nil, errors.New("the link doesn't lead to a video")
		}
	}

	jar, err := cookiejar.New(nil)
	if err != nil {
		return nil, err
	}
	cj := *c
	cj.Jar = jar
	page, _, err := fetchPage(ctx, &cj, "https://www.tiktok.com/@/video/"+id)
	if err != nil {
		return nil, err
	}
	item, err := ttParse(page)
	if err != nil {
		return nil, err
	}

	addr, w, h := ttBest(item)
	if addr == "" {
		return nil, errors.New("no video in the post: it may be a photo slideshow")
	}
	cu, err := url.Parse(addr)
	if err != nil {
		return nil, err
	}
	var cookies []string
	for _, ck := range jar.Cookies(cu) {
		cookies = append(cookies, ck.Name+"="+ck.Value)
	}
	t, _, _ := strings.Cut(item.Desc, "\n")
	return &Media{
		Site:    "tiktok",
		ID:      id,
		Title:   t,
		URL:     addr,
		Ext:     "mp4",
		Quality: fmt.Sprintf("%dp", min(w, h)),
		Headers: map[string]string{
			"Referer": "https://www.tiktok.com/",
			"Cookie":  strings.Join(cookies, "; "),
		},
	}, nil
}

func ttVideoID(u *url.URL) string {
	if m := ttPathID.FindStringSubmatch(u.Path); m != nil {
		return m[1]
	}
	return ""
}

func ttParse(page string) (*ttItem, error) {
	m := ttData.FindStringSubmatch(page)
	if m == nil {
		return nil, errors.New("no post data on the page")
	}
	var data struct {
		Scope struct {
			Detail struct {
				StatusCode int    `json:"statusCode"`
				StatusMsg  string `json:"statusMsg"`
				ItemInfo   struct {
					ItemStruct ttItem `json:"itemStruct"`
				} `json:"itemInfo"`
			} `json:"webapp.video-detail"`
		} `json:"__DEFAULT_SCOPE__"`
	}
	if err := json.Unmarshal([]byte(m[1]), &data); err != nil {
		return nil, fmt.Errorf("post data: %w", err)
	}
	d := data.Scope.Detail
	if d.StatusCode != 0 {
		if d.StatusMsg == "" {
			d.StatusMsg = fmt.Sprintf("status %d", d.StatusCode)
		}
		return nil, fmt.Errorf("video unavailable (it may be private or deleted): %s", d.StatusMsg)
	}
	return &d.ItemInfo.ItemStruct, nil
}

// ttBest returns the highest-bitrate H.264 stream, falling back to playAddr.
// H.265 variants are skipped since not every player handles them.
func ttBest(it *ttItem) (addr string, w, h int) {
	best := -1
	for _, b := range it.Video.BitrateInfo {
		if b.CodecType != "h264" || len(b.PlayAddr.URLList) == 0 || b.Bitrate <= best {
			continue
		}
		best = b.Bitrate
		addr, w, h = b.PlayAddr.URLList[0], b.PlayAddr.Width, b.PlayAddr.Height
	}
	if addr == "" {
		addr, w, h = it.Video.PlayAddr, it.Video.Width, it.Video.Height
	}
	return addr, w, h
}
