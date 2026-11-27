package extractor

import (
	"net/url"
	"testing"
)

func TestTTVideoID(t *testing.T) {
	tests := []struct {
		url, want string
	}{
		{"https://www.tiktok.com/@scout2015/video/6718335390845095173?lang=en", "6718335390845095173"},
		{"https://m.tiktok.com/v/6718335390845095173.html", "6718335390845095173"},
		{"https://vm.tiktok.com/ZMh9Xyz12/", ""},
	}
	for _, tt := range tests {
		u, _ := url.Parse(tt.url)
		if got := ttVideoID(u); got != tt.want {
			t.Errorf("%s: got %q, want %q", tt.url, got, tt.want)
		}
	}
}

func TestTTParse(t *testing.T) {
	page := `<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">` +
		`{"__DEFAULT_SCOPE__":{"webapp.video-detail":{"statusCode":0,"itemInfo":{"itemStruct":{"id":"1","desc":"hi\nthere","video":{` +
		`"playAddr":"fallback","width":576,"height":1024,"bitrateInfo":[` +
		`{"Bitrate":900,"CodecType":"h264","PlayAddr":{"Width":540,"Height":960,"UrlList":["low"]}},` +
		`{"Bitrate":3000,"CodecType":"h265_hvc1","PlayAddr":{"Width":720,"Height":1280,"UrlList":["hevc"]}},` +
		`{"Bitrate":2000,"CodecType":"h264","PlayAddr":{"Width":576,"Height":1024,"UrlList":["best","backup"]}}` +
		`]}}}}}}</script>`
	it, err := ttParse(page)
	if err != nil {
		t.Fatal(err)
	}
	if addr, w, h := ttBest(it); addr != "best" || w != 576 || h != 1024 {
		t.Errorf("got %s %dx%d, want best 576x1024", addr, w, h)
	}

	_, err = ttParse(`<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">` +
		`{"__DEFAULT_SCOPE__":{"webapp.video-detail":{"statusCode":10204,"statusMsg":"item doesn't exist"}}}</script>`)
	if err == nil {
		t.Error("deleted video: want an error")
	}
}
