package extractor

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

// xcom handles posts on X/Twitter (x.com/<user>/status/..., twitter.com/...). It
// reads the post from the syndication API behind X's embed widget, which needs
// no login and lists progressive MP4s.
type xcom struct{}

func init() { register(xcom{}) }

func (xcom) Name() string { return "x" }

func (xcom) Match(u *url.URL) bool {
	return hostIs(u, "x.com", "twitter.com")
}

var (
	xPathID  = regexp.MustCompile(`/status(?:es)?/(\d+)`)
	xSize    = regexp.MustCompile(`/(\d+)x(\d+)/`)
	xTcoLink = regexp.MustCompile(`\s*https://t\.co/\S+`)
)

type xTweet struct {
	Typename     string    `json:"__typename"`
	Text         string    `json:"text"`
	MediaDetails []xMedia  `json:"mediaDetails"`
	QuotedTweet  *struct { // the post this one quotes, if any
		MediaDetails []xMedia `json:"mediaDetails"`
	} `json:"quoted_tweet"`
}

type xMedia struct {
	Type      string `json:"type"`
	VideoInfo struct {
		Variants []xVariant `json:"variants"`
	} `json:"video_info"`
}

type xVariant struct {
	Bitrate     int    `json:"bitrate"`
	ContentType string `json:"content_type"`
	URL         string `json:"url"`
}

func (xcom) Extract(ctx context.Context, c *http.Client, u *url.URL) (*Media, error) {
	m := xPathID.FindStringSubmatch(u.Path)
	if m == nil {
		return nil, errors.New("no post ID in the URL")
	}
	id := m[1]

	t, err := xFetchTweet(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if t.Typename == "TweetTombstone" {
		return nil, errors.New("post unavailable: it may be deleted, private or age-restricted")
	}

	media := t.MediaDetails
	if t.QuotedTweet != nil {
		media = append(media, t.QuotedTweet.MediaDetails...)
	}
	v := xBest(media)
	if v == nil {
		return nil, errors.New("no video in the post")
	}
	quality := "unknown"
	if s := xSize.FindStringSubmatch(v.URL); s != nil {
		w, _ := strconv.Atoi(s[1])
		h, _ := strconv.Atoi(s[2])
		quality = fmt.Sprintf("%dp", min(w, h))
	}
	title, _, _ := strings.Cut(strings.TrimSpace(xTcoLink.ReplaceAllString(t.Text, "")), "\n")
	return &Media{Site: "x", ID: id, Title: title, URL: v.URL, Ext: "mp4", Quality: quality}, nil
}

func xFetchTweet(ctx context.Context, c *http.Client, id string) (*xTweet, error) {
	q := url.Values{"id": {id}, "token": {xToken(id)}, "lang": {"en"}}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://cdn.syndication.twimg.com/tweet-result?"+q.Encode(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", UserAgent)
	resp, err := c.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return nil, errors.New("post not found")
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("syndication API: %s", resp.Status)
	}
	var t xTweet
	if err := json.NewDecoder(resp.Body).Decode(&t); err != nil {
		return nil, fmt.Errorf("syndication API: %w", err)
	}
	return &t, nil
}

// xBest returns the highest-bitrate MP4 of the first video or GIF in media.
func xBest(media []xMedia) *xVariant {
	for _, md := range media {
		if md.Type != "video" && md.Type != "animated_gif" {
			continue
		}
		var best *xVariant
		for i, v := range md.VideoInfo.Variants {
			if v.ContentType == "video/mp4" && (best == nil || v.Bitrate > best.Bitrate) {
				best = &md.VideoInfo.Variants[i]
			}
		}
		if best != nil {
			return best
		}
	}
	return nil
}

// xToken is the token X's embed widget sends along with a post ID:
// ((id / 1e15) * Math.PI).toString(36) with zeros and the dot removed. The
// fraction digits follow V8, which stops as soon as they identify the number.
func xToken(id string) string {
	n, _ := strconv.ParseFloat(id, 64)
	// The float64() conversions here and below stop the compiler fusing a
	// multiplication and a subtraction into one FMA, which skips the rounding
	// JavaScript does in between.
	v := float64(n / 1e15 * math.Pi)
	ip, fp := math.Modf(v)
	delta := max(0.5*(math.Nextafter(v, math.Inf(1))-v), math.SmallestNonzeroFloat64)
	var frac []byte
	for fp >= delta {
		fp = float64(fp * 36)
		delta *= 36
		d := byte(fp)
		frac = append(frac, d)
		fp -= float64(d)
		if (fp > 0.5 || (fp == 0.5 && d&1 == 1)) && fp+delta > 1 {
			// Round up, carrying into earlier digits.
			for {
				last := len(frac) - 1
				if last < 0 {
					ip++
					break
				}
				if frac[last]+1 < 36 {
					frac[last]++
					break
				}
				frac = frac[:last]
			}
			break
		}
	}
	b := strconv.AppendInt(nil, int64(ip), 36)
	for _, d := range frac {
		b = strconv.AppendInt(b, int64(d), 36)
	}
	return strings.ReplaceAll(string(b), "0", "")
}
