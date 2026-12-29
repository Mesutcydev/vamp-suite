package main

import (
	"context"
	"os"
	"slices"
	"strconv"
	"testing"
	"time"
)

type fakeFileInfo struct {
	dir bool
}

func (f fakeFileInfo) Name() string       { return "renderD128" }
func (f fakeFileInfo) Size() int64        { return 0 }
func (f fakeFileInfo) Mode() os.FileMode  { return 0666 }
func (f fakeFileInfo) ModTime() time.Time { return time.Time{} }
func (f fakeFileInfo) IsDir() bool        { return f.dir }
func (f fakeFileInfo) Sys() any           { return nil }

const sampleEncoders = `Encoders:
 V..... = Video
 V..... libx264              libx264 H.264 / AVC
 V..... h264_vaapi           H.264/AVC (VAAPI)
 V..... h264_nvenc           NVIDIA NVENC H.264 encoder
 A..... aac                  AAC
`

func TestProbeEncoderVAAPI(t *testing.T) {
	enc := probeVideoEncoderWithEnv(context.Background(), "ffmpeg", encoderProbeEnv{
		glob:         func(string) ([]string, error) { return []string{"/dev/dri/renderD129", "/dev/dri/renderD128"}, nil },
		stat:         func(string) (os.FileInfo, error) { return fakeFileInfo{}, nil },
		listEncoders: func(context.Context, string) (string, error) { return sampleEncoders, nil },
		testEncoder: func(_ context.Context, _ string, e videoEncoder) bool {
			return e.kind == encoderVAAPI && e.device == "/dev/dri/renderD128"
		},
		getenv: func(string) string { return "" },
	})
	if enc.kind != encoderVAAPI || enc.name != "h264_vaapi" || enc.device != "/dev/dri/renderD128" {
		t.Fatalf("expected VA-API on renderD128, got %+v", enc)
	}
}

func TestProbeEncoderVAAPIFailsFallbackNVENC(t *testing.T) {
	enc := probeVideoEncoderWithEnv(context.Background(), "ffmpeg", encoderProbeEnv{
		glob:         func(string) ([]string, error) { return []string{"/dev/dri/renderD128"}, nil },
		stat:         func(string) (os.FileInfo, error) { return fakeFileInfo{}, nil },
		listEncoders: func(context.Context, string) (string, error) { return sampleEncoders, nil },
		testEncoder: func(_ context.Context, _ string, e videoEncoder) bool {
			return e.kind == encoderNVENC
		},
		getenv: func(string) string { return "" },
	})
	if enc.kind != encoderNVENC || enc.name != "h264_nvenc" {
		t.Fatalf("expected NVENC fallback, got %+v", enc)
	}
}

func TestProbeEncoderFallbackX264(t *testing.T) {
	enc := probeVideoEncoderWithEnv(context.Background(), "ffmpeg", encoderProbeEnv{
		glob:         func(string) ([]string, error) { return nil, nil },
		stat:         func(string) (os.FileInfo, error) { return fakeFileInfo{}, nil },
		listEncoders: func(context.Context, string) (string, error) { return sampleEncoders, nil },
		testEncoder:  func(context.Context, string, videoEncoder) bool { return false },
		getenv:       func(string) string { return "" },
	})
	if enc.kind != encoderX264 || enc.name != "libx264" {
		t.Fatalf("expected libx264 fallback, got %+v", enc)
	}
}

func TestProbeEncoderOverrideX264(t *testing.T) {
	called := false
	enc := probeVideoEncoderWithEnv(context.Background(), "ffmpeg", encoderProbeEnv{
		listEncoders: func(context.Context, string) (string, error) {
			called = true
			return sampleEncoders, nil
		},
		getenv: func(k string) string {
			if k == "VAMP_VIDEO_ENCODER" {
				return "x264"
			}
			return ""
		},
	})
	if enc.kind != encoderX264 || called {
		t.Fatalf("expected x264 override without probing, got enc=%+v called=%v", enc, called)
	}
}

func TestEncoderFFmpegArgs(t *testing.T) {
	vaapi := videoEncoder{kind: encoderVAAPI, name: "h264_vaapi", device: "/dev/dri/renderD128"}.ffmpegArgs(1280, 720, 1280, 720)
	for _, want := range []string{"-vaapi_device", "/dev/dri/renderD128", "scale=1280:720,format=nv12,hwupload", "h264_vaapi", "-aud"} {
		if !slices.Contains(vaapi, want) {
			t.Errorf("VA-API args missing %q: %v", want, vaapi)
		}
	}

	for encoder, want := range map[videoEncoder]int{
		softwareEncoder():                             60,
		softwareEncoder().withFPS(120):                60,
		softwareEncoder().withFPS(portalFPS):          24,
		videoEncoder{kind: encoderNVENC}:              60,
		videoEncoder{kind: encoderVAAPI}.withFPS(120): 120,
	} {
		args := encoder.ffmpegArgs(1280, 720, 1280, 720)
		rate := strconv.Itoa(want)
		if args[slices.Index(args, "-framerate")+1] != rate || args[slices.Index(args, "-g")+1] != rate {
			t.Errorf("%+v: want %d fps, got %v", encoder, want, args)
		}
	}

	nvenc := videoEncoder{kind: encoderNVENC, name: "h264_nvenc"}.ffmpegArgs(1280, 720, 1280, 720)
	for _, want := range []string{"h264_nvenc", "-forced-idr", "-aud"} {
		if !slices.Contains(nvenc, want) {
			t.Errorf("NVENC args missing %q: %v", want, nvenc)
		}
	}

	x264 := softwareEncoder().ffmpegArgs(1280, 720, 1280, 720)
	for _, want := range []string{"libx264", "ultrafast", "zerolatency", "aud=1:repeat-headers=1"} {
		if !slices.Contains(x264, want) {
			t.Errorf("libx264 args missing %q: %v", want, x264)
		}
	}
}
