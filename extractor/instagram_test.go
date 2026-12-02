package extractor

import (
	"net/url"
	"testing"
)

func TestIGCode(t *testing.T) {
	tests := []struct {
		url, want string
	}{
		{"https://www.instagram.com/reel/DZX7v6Ao5rt/?igsh=abc", "DZX7v6Ao5rt"},
		{"https://www.instagram.com/p/DZX7v6Ao5rt/", "DZX7v6Ao5rt"},
		{"https://www.instagram.com/reels/DZX7v6Ao5rt/", "DZX7v6Ao5rt"},
		{"https://www.instagram.com/smorealicious/reel/DZX7v6Ao5rt/", "DZX7v6Ao5rt"},
		{"https://www.instagram.com/share/reel/BAe1xYz2/", ""},
		{"https://www.instagram.com/natgeo/", ""},
	}
	for _, tt := range tests {
		u, _ := url.Parse(tt.url)
		if got := igCode(u); got != tt.want {
			t.Errorf("%s: got %q, want %q", tt.url, got, tt.want)
		}
	}
}

func TestIGFindPost(t *testing.T) {
	// The author's other posts come first, as on the real page.
	page := `<script type="application/json" data-sjs>{"other":"x"}</script>` +
		`<script type="application/json" data-sjs>{"data":{"timeline":[` +
		`{"code":"OTHER","media_type":2,"video_versions":[{"url":"https://cdn/other.mp4"}]}],` +
		`"media":{"code":"ABC","media_type":2,"caption":{"text":"first line\nsecond"},` +
		`"video_versions":[{"type":101,"url":"https://cdn/a.mp4?efg=eyJ2ZW5jb2RlX3RhZyI6Inhwdl9wcm9ncmVzc2l2ZS5JTlNUQUdSQU0uQ0xJUFMuQzMuNzIwLmRhc2hfYmFzZWxpbmVfMV92MSJ9"},{"type":102,"url":"https://cdn/b.mp4"}]}}}</script>`
	p := igFindPost(page, "ABC")
	if p == nil {
		t.Fatal("post not found")
	}
	v := igBestVideo(p)
	if v == nil || v.URL[:16] != "https://cdn/a.mp" {
		t.Fatalf("got %+v", v)
	}
	if q := igQuality(v); q != "720p" {
		t.Errorf("quality: got %q, want 720p", q)
	}
	if p.Caption == nil || p.Caption.Text != "first line\nsecond" {
		t.Errorf("caption: got %+v", p.Caption)
	}
	if igFindPost(page, "MISSING") != nil {
		t.Error("missing post: want nil")
	}
}

func TestIGBestVideoCarousel(t *testing.T) {
	p := &igPost{CarouselMedia: []igPost{
		{},
		{VideoVersions: []igVideoVersion{{URL: "second", Width: 1080, Height: 1920}}},
	}}
	v := igBestVideo(p)
	if v == nil || v.URL != "second" || igQuality(v) != "1080p" {
		t.Errorf("got %+v", v)
	}
	if igBestVideo(&igPost{CarouselMedia: []igPost{{}}}) != nil {
		t.Error("photos only: want nil")
	}

	// The has_audio flag comes from the carousel item, not the post.
	no := false
	item, _ := igBestVideoItem(&igPost{CarouselMedia: []igPost{
		{VideoVersions: []igVideoVersion{{URL: "x"}}, HasAudio: &no},
	}})
	if item == nil || item.HasAudio == nil || *item.HasAudio {
		t.Errorf("carousel item has_audio: got %+v", item)
	}
}

func TestIGHasAudio(t *testing.T) {
	wrap := func(post string) string {
		return `<script type="application/json" data-sjs>{"media":` + post + `}</script>`
	}
	tests := []struct {
		post   string
		silent bool
	}{
		{`{"code":"A","media_type":2,"has_audio":false,"video_versions":[{"url":"u"}]}`, true},
		{`{"code":"A","media_type":2,"has_audio":true,"video_versions":[{"url":"u"}]}`, false},
		{`{"code":"A","media_type":2,"video_versions":[{"url":"u"}]}`, false},
	}
	for _, tt := range tests {
		p := igFindPost(wrap(tt.post), "A")
		if p == nil {
			t.Fatalf("%s: post not found", tt.post)
		}
		if got := p.HasAudio != nil && !*p.HasAudio; got != tt.silent {
			t.Errorf("%s: silent = %v, want %v", tt.post, got, tt.silent)
		}
	}
}
