package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

type encoderKind string

const (
	encoderVAAPI encoderKind = "vaapi"
	encoderNVENC encoderKind = "nvenc"
	encoderX264  encoderKind = "x264"
)

type videoEncoder struct {
	kind   encoderKind
	name   string // FFmpeg encoder name: h264_vaapi, h264_nvenc, libx264
	device string // DRM render node path when kind == encoderVAAPI
	fps    int    // 0 means defaultFPS
}

const (
	defaultFPS = 60
	fastFPS    = 120
	// The portal path asks the compositor for exactly this rate, and not every
	// desktop offers another one.
	portalFPS = 24
)

func (e videoEncoder) rate() int {
	if e.fps > 0 {
		return e.fps
	}
	return defaultFPS
}

// withFPS applies the requested rate. Only a graphics card encoder keeps up
// with 120 fps, so libx264 stays at the default.
func (e videoEncoder) withFPS(fps int) videoEncoder {
	if e.kind == encoderX264 {
		fps = min(fps, defaultFPS)
	}
	e.fps = fps
	return e
}

func softwareEncoder() videoEncoder {
	return videoEncoder{kind: encoderX264, name: "libx264"}
}

func (e videoEncoder) eventCode() eventCode {
	switch e.kind {
	case encoderVAAPI:
		return "encoder.vaapi"
	case encoderNVENC:
		return "encoder.nvenc"
	default:
		return "encoder.x264"
	}
}

func (e videoEncoder) ffmpegArgs(srcW, srcH, dstW, dstH int) []string {
	size := strconv.Itoa(srcW) + "x" + strconv.Itoa(srcH)
	scale := "scale=" + strconv.Itoa(dstW) + ":" + strconv.Itoa(dstH)
	rate := strconv.Itoa(e.rate()) // also the keyframe interval: one a second
	base := []string{
		"-hide_banner", "-loglevel", "error", "-nostdin",
		"-f", "rawvideo", "-pixel_format", "bgr0", "-video_size", size,
		"-framerate", rate, "-i", "pipe:0", "-an",
	}
	switch e.kind {
	case encoderVAAPI:
		return append(base,
			"-vaapi_device", e.device,
			"-vf", scale+",format=nv12,hwupload",
			"-c:v", "h264_vaapi", "-g", rate, "-bf", "0", "-aud", "1",
			"-f", "h264", "pipe:1")
	case encoderNVENC:
		return append(base,
			"-vf", scale, "-pix_fmt", "yuv420p",
			"-c:v", "h264_nvenc", "-preset", "p1", "-tune", "ull", "-zerolatency", "1",
			// Constant quality like the other encoders; the default is a fixed
			// 2 Mbit/s, which turns to blocks at 60 fps.
			"-rc", "vbr", "-cq", "23", "-b:v", "0",
			"-g", rate, "-bf", "0", "-aud", "1", "-forced-idr", "1",
			"-f", "h264", "pipe:1")
	default:
		return append(base,
			"-vf", scale, "-pix_fmt", "yuv420p",
			"-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
			"-threads", "2", "-g", rate, "-x264-params", "aud=1:repeat-headers=1",
			"-f", "h264", "pipe:1")
	}
}

type encoderProbeEnv struct {
	glob         func(pattern string) ([]string, error)
	stat         func(path string) (os.FileInfo, error)
	listEncoders func(ctx context.Context, ffmpeg string) (string, error)
	testEncoder  func(ctx context.Context, ffmpeg string, enc videoEncoder) bool
	getenv       func(key string) string
}

func defaultEncoderProbeEnv() encoderProbeEnv {
	return encoderProbeEnv{
		glob: filepath.Glob,
		stat: os.Stat,
		listEncoders: func(ctx context.Context, ffmpeg string) (string, error) {
			out, err := exec.CommandContext(ctx, ffmpeg, "-hide_banner", "-encoders").Output()
			return string(out), err
		},
		testEncoder: func(ctx context.Context, ffmpeg string, enc videoEncoder) bool {
			probeCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
			defer cancel()
			var args []string
			switch enc.kind {
			case encoderVAAPI:
				args = []string{
					"-hide_banner", "-loglevel", "error", "-nostdin",
					"-vaapi_device", enc.device,
					"-f", "lavfi", "-i", "color=c=black:s=256x256:r=1",
					"-frames:v", "1", "-vf", "format=nv12,hwupload",
					"-c:v", "h264_vaapi", "-f", "null", "-",
				}
			case encoderNVENC:
				args = []string{
					"-hide_banner", "-loglevel", "error", "-nostdin",
					"-f", "lavfi", "-i", "color=c=black:s=256x256:r=1",
					"-frames:v", "1", "-pix_fmt", "yuv420p",
					"-c:v", "h264_nvenc", "-f", "null", "-",
				}
			default:
				return true
			}
			return exec.CommandContext(probeCtx, ffmpeg, args...).Run() == nil
		},
		getenv: os.Getenv,
	}
}

func hasFFmpegEncoder(listing, name string) bool {
	for _, line := range strings.Split(listing, "\n") {
		fields := strings.Fields(line)
		// FFmpeg encoder rows begin with capability flags (e.g. "V.....") followed by the codec name.
		if len(fields) >= 2 && strings.HasPrefix(fields[0], "V") && fields[1] == name {
			return true
		}
	}
	return false
}

func findRenderNodes(env encoderProbeEnv) []string {
	matches, err := env.glob("/dev/dri/renderD*")
	if err != nil || len(matches) == 0 {
		return nil
	}
	sort.Strings(matches)
	var nodes []string
	for _, path := range matches {
		if info, err := env.stat(path); err == nil && !info.IsDir() {
			nodes = append(nodes, path)
		}
	}
	return nodes
}

func probeVideoEncoder(ctx context.Context, ffmpeg string) videoEncoder {
	return probeVideoEncoderWithEnv(ctx, ffmpeg, defaultEncoderProbeEnv())
}

func probeVideoEncoderWithEnv(ctx context.Context, ffmpeg string, env encoderProbeEnv) videoEncoder {
	override := ""
	if env.getenv != nil {
		override = strings.ToLower(strings.TrimSpace(env.getenv("VAMP_VIDEO_ENCODER")))
	}
	if override == "x264" || override == "libx264" || override == "software" {
		return softwareEncoder()
	}

	probeCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	listing, err := env.listEncoders(probeCtx, ffmpeg)
	if err != nil {
		return softwareEncoder()
	}

	tryVAAPI := override == "" || override == "auto" || override == "vaapi"
	tryNVENC := override == "" || override == "auto" || override == "nvenc"

	if tryVAAPI && hasFFmpegEncoder(listing, "h264_vaapi") {
		for _, node := range findRenderNodes(env) {
			candidate := videoEncoder{kind: encoderVAAPI, name: "h264_vaapi", device: node}
			if env.testEncoder(probeCtx, ffmpeg, candidate) {
				return candidate
			}
		}
	}

	if tryNVENC && hasFFmpegEncoder(listing, "h264_nvenc") {
		candidate := videoEncoder{kind: encoderNVENC, name: "h264_nvenc"}
		if env.testEncoder(probeCtx, ffmpeg, candidate) {
			return candidate
		}
	}

	return softwareEncoder()
}
