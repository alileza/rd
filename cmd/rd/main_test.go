package main

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// TestConvertAudio runs the real ffmpeg on a generated clip served over HTTP:
// a clip with sound becomes an MP3, a silent clip gives errNoAudio.
func TestConvertAudio(t *testing.T) {
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg not installed")
	}
	dir := t.TempDir()
	clip := func(name string, sound bool) {
		args := []string{"-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc=duration=1:size=160x120:rate=10"}
		if sound {
			args = append(args, "-f", "lavfi", "-i", "sine=frequency=440:duration=1", "-shortest")
		}
		args = append(args, "-c:v", "libx264", "-pix_fmt", "yuv420p", filepath.Join(dir, name))
		if out, err := exec.Command(ffmpeg, args...).CombinedOutput(); err != nil {
			t.Fatalf("make %s: %v\n%s", name, err, out)
		}
	}
	clip("sound.mp4", true)
	clip("silent.mp4", false)
	srv := httptest.NewServer(http.FileServer(http.Dir(dir)))
	defer srv.Close()

	mp3 := []string{"-map", "0:a:0", "-c:a", "libmp3lame", "-q:a", "2", "-f", "mp3"}
	out := filepath.Join(t.TempDir(), "a.mp3")
	if err := convert(context.Background(), ffmpeg, nil, out, []input{{"video", srv.URL + "/sound.mp4"}}, mp3...); err != nil {
		t.Fatalf("clip with sound: %v", err)
	}
	if st, err := os.Stat(out); err != nil || st.Size() == 0 {
		t.Fatalf("clip with sound: no MP3 written (%v)", err)
	}

	out = filepath.Join(t.TempDir(), "b.mp3")
	err = convert(context.Background(), ffmpeg, nil, out, []input{{"video", srv.URL + "/silent.mp4"}}, mp3...)
	if !errors.Is(err, errNoAudio) {
		t.Fatalf("silent clip: got %v, want errNoAudio", err)
	}
	if _, err := os.Stat(out); !os.IsNotExist(err) {
		t.Errorf("silent clip: %s should not exist", out)
	}
}
