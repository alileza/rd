package extractor

import (
	"net/url"
	"testing"
)

func TestJSONStringNear(t *testing.T) {
	page := `{"video":{"id":"111","browser_native_hd_url":"https:\/\/cdn\/a.mp4?x=1%3D"}}` +
		`{"video":{"id":"222","browser_native_hd_url":null}}` +
		`{"video":{"browser_native_hd_url":"https:\/\/cdn\/b.mp4","id":"333"}}`

	tests := []struct {
		id, want string
	}{
		{"111", "https://cdn/a.mp4?x=1%3D"},
		{"333", "https://cdn/b.mp4"},
		{"", "https://cdn/a.mp4?x=1%3D"},
		{"999", "https://cdn/a.mp4?x=1%3D"},
	}
	for _, tt := range tests {
		if got := jsonStringNear(page, "browser_native_hd_url", tt.id); got != tt.want {
			t.Errorf("id=%q: got %q, want %q", tt.id, got, tt.want)
		}
	}
	if got := jsonStringNear(page, "playable_url", "111"); got != "" {
		t.Errorf("missing key: got %q", got)
	}
}

func TestFBVideoID(t *testing.T) {
	tests := []struct {
		url, page, want string
	}{
		{"https://www.facebook.com/reel/1234567890", "", "1234567890"},
		{"https://www.facebook.com/watch/?v=10155529876156509", "", "10155529876156509"},
		{"https://www.facebook.com/watch/?v=98765", `"video_id":"111"`, "98765"},
		// The ID becomes the file name, so anything but digits is ignored.
		{"https://www.facebook.com/watch/?v=../../tmp/evil", `"video_id":"222"`, "222"},
		{"https://www.facebook.com/watch/?v=abc/def", "", "unknown"},
	}
	for _, tt := range tests {
		u, _ := url.Parse(tt.url)
		if got := fbVideoID(u, tt.page); got != tt.want {
			t.Errorf("%s: got %q, want %q", tt.url, got, tt.want)
		}
	}
}
