package extractor

import "testing"

func TestXToken(t *testing.T) {
	// From node: ((id / 1e15) * Math.PI).toString(36).replace(/(0+|\.)/g, "").
	tests := []struct{ id, want string }{
		{"1793300212862484790", "4chth4qlkes"},
		{"2081540935616233972", "51ncqergi6v"},
		{"2084460084147433766", "51wivqgusxd"},
		{"20", "6dq1a2xwd93"},
		{"1", "bhi2ay3f28n"},
		{"3", "ygi6wua96pp"},
		{"7", "28eig4mnxfp"},
		{"123456789012345678", "arumtis9w99"},
		{"999999999999999999", "2f9lc2ug9mm"},
		{"1600000000000000000", "3vmjqiybmlu"},
	}
	for _, tt := range tests {
		if got := xToken(tt.id); got != tt.want {
			t.Errorf("%s: got %q, want %q", tt.id, got, tt.want)
		}
	}
}

func TestXBest(t *testing.T) {
	media := []xMedia{
		{Type: "photo"},
		{Type: "video"},
	}
	media[1].VideoInfo.Variants = []xVariant{
		{ContentType: "application/x-mpegURL", URL: "hls"},
		{ContentType: "video/mp4", Bitrate: 832000, URL: "360"},
		{ContentType: "video/mp4", Bitrate: 10368000, URL: "1080"},
		{ContentType: "video/mp4", Bitrate: 2176000, URL: "720"},
	}
	if v := xBest(media); v == nil || v.URL != "1080" {
		t.Errorf("got %+v, want 1080", v)
	}
	if v := xBest(media[:1]); v != nil {
		t.Errorf("photo only: got %+v", v)
	}
}
