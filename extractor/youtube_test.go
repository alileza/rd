package extractor

import (
	"net/url"
	"testing"
)

func TestYTVideoID(t *testing.T) {
	tests := []struct {
		url, want string
	}{
		{"https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10", "dQw4w9WgXcQ"},
		{"https://m.youtube.com/watch?v=dQw4w9WgXcQ", "dQw4w9WgXcQ"},
		{"https://www.youtube.com/shorts/1DhIUBsaaVc?feature=share", "1DhIUBsaaVc"},
		{"https://youtube.com/live/dQw4w9WgXcQ", "dQw4w9WgXcQ"},
		{"https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ", "dQw4w9WgXcQ"},
		{"https://youtu.be/dQw4w9WgXcQ?si=abc", "dQw4w9WgXcQ"},
		{"https://www.youtube.com/@YouTube", ""},
		{"https://www.youtube.com/watch?v=short", ""},
	}
	for _, tt := range tests {
		u, _ := url.Parse(tt.url)
		if got := ytVideoID(u); got != tt.want {
			t.Errorf("%s: got %q, want %q", tt.url, got, tt.want)
		}
	}
}

func TestYTPick(t *testing.T) {
	formats := []ytFormat{
		{Itag: 18, URL: "18", MimeType: `video/mp4; codecs="avc1.42001E, mp4a.40.2"`, Width: 640, Height: 360},
	}
	adaptive := []ytFormat{
		{Itag: 399, URL: "399", MimeType: `video/mp4; codecs="av01.0.08M.08"`, Width: 1920, Height: 1080},
		{Itag: 136, URL: "136", MimeType: `video/mp4; codecs="avc1.4d401f"`, Width: 1280, Height: 720},
		{Itag: 248, URL: "248", MimeType: `video/webm; codecs="vp9"`, Width: 1920, Height: 1080},
		// Vertical: 1080x1920 is 1080p and beats 720p.
		{Itag: 137, URL: "137", MimeType: `video/mp4; codecs="avc1.640028"`, Width: 1080, Height: 1920},
		{Itag: 139, URL: "139", MimeType: `audio/mp4; codecs="mp4a.40.5"`, Bitrate: 50000},
		{Itag: 140, URL: "140-drc", MimeType: `audio/mp4; codecs="mp4a.40.2"`, Bitrate: 140000, IsDrc: true},
		{Itag: 140, URL: "140", MimeType: `audio/mp4; codecs="mp4a.40.2"`, Bitrate: 130000},
		{Itag: 251, URL: "251", MimeType: `audio/webm; codecs="opus"`, Bitrate: 160000},
	}
	prog, video, audio := ytPick(formats, adaptive)
	if prog == nil || prog.URL != "18" {
		t.Errorf("prog: got %+v", prog)
	}
	if video == nil || video.URL != "137" {
		t.Errorf("video: got %+v", video)
	}
	if audio == nil || audio.URL != "140" {
		t.Errorf("audio: got %+v", audio)
	}

	if prog, video, audio := ytPick(nil, nil); prog != nil || video != nil || audio != nil {
		t.Errorf("empty: got %v %v %v", prog, video, audio)
	}
}
