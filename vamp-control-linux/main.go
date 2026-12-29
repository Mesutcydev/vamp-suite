package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"
)

func main() {
	port := flag.Int("port", 0, "local port for the interface (0 picks a free port)")
	stateDir := flag.String("state-dir", "", "private directory for identity and trusted Macs")
	name := flag.String("name", "", "name shown on the Mac's approval prompt (defaults to the hostname)")
	noOpen := flag.Bool("no-open", false, "serve the interface without opening a window (prints the URL)")
	printURL := flag.Bool("print-url", false, "print the local interface URL to stdout")
	noDiscovery := flag.Bool("no-discovery", false, "disable local network discovery")
	browserPref := flag.String("browser", "auto", "interface window: auto, app, or default")
	showVersion := flag.Bool("version", false, "print the version")
	flag.Parse()

	if *showVersion {
		fmt.Println("vamp-control-linux " + appVersion)
		return
	}
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		fmt.Fprintln(os.Stderr, "Vamp Control for Linux requires Linux (X11 not required: it targets Wayland and X11 desktops such as Omarchy).")
		os.Exit(1)
	}

	st, err := loadStore(*stateDir, *name)
	if err != nil {
		fmt.Fprintln(os.Stderr, "Vamp Control:", err)
		os.Exit(1)
	}
	lock, err := lockState(st.dirPath())
	if err != nil {
		fmt.Fprintln(os.Stderr, "Vamp Control:", err)
		_ = exec.Command("notify-send", "-a", "Vamp Control", "Vamp Control", err.Error()).Run()
		return
	}
	defer lock.Close()
	h := newHub()
	eng := newEngine(st, h, st.dirPath(), !*noDiscovery)
	defer eng.close()

	srv, err := newServer(eng, h, *port)
	if err != nil {
		fmt.Fprintln(os.Stderr, "Vamp Control: could not start the local interface:", err)
		os.Exit(1)
	}
	srv.start()
	defer srv.stop()

	if *printURL {
		fmt.Println(srv.url)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if *noOpen {
		fmt.Fprintln(os.Stderr, "Vamp Control is listening on", srv.url)
		<-ctx.Done()
		return
	}

	child, launchedDefault, err := launchInterface(srv.url, st.dirPath(), *browserPref)
	if err != nil {
		fmt.Fprintln(os.Stderr, "Vamp Control:", err)
		fmt.Fprintln(os.Stderr, "Open this URL in a browser:", srv.url)
		<-ctx.Done()
		return
	}
	if child != nil {
		// App window mode: the app lives exactly as long as its window.
		done := make(chan error, 1)
		go func() { done <- child.Wait() }()
		select {
		case <-ctx.Done():
			if child.Process != nil {
				_ = child.Process.Kill()
			}
			<-done
		case <-done:
		}
		return
	}
	if launchedDefault {
		// A normal browser tab cannot be watched directly; end the session
		// shortly after the last open interface disconnects.
		srv.onClientGone = func() {
			time.Sleep(4 * time.Second)
			if srv.clients.Load() == 0 {
				stop()
			}
		}
		<-ctx.Done()
		return
	}
	fmt.Fprintln(os.Stderr, "No Chromium-based browser was found. Open this URL in a browser:", srv.url)
	<-ctx.Done()
}

// lockState allows one running copy per state directory. The system releases
// the lock when the process ends, however it ends.
func lockState(dir string) (*os.File, error) {
	f, err := os.OpenFile(filepath.Join(dir, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		f.Close()
		return nil, errors.New("Vamp Control is already running.")
	}
	return f, nil
}

// launchInterface opens the local interface in a chromeless app window when a
// Chromium-family browser is available, falling back to the default browser.
// It returns a child process in app mode, or launchedDefault=true for xdg-open.
func launchInterface(url, stateDir, preference string) (*exec.Cmd, bool, error) {
	if preference == "default" {
		if err := openDefaultBrowser(url); err != nil {
			return nil, false, err
		}
		return nil, true, nil
	}
	browser := findChromium()
	if browser == "" {
		if preference == "app" {
			return nil, false, errors.New("no Chromium-based browser found (install chromium for the app window)")
		}
		if err := openDefaultBrowser(url); err != nil {
			return nil, false, err
		}
		return nil, true, nil
	}
	profile := filepath.Join(stateDir, "browser-profile")
	if err := os.MkdirAll(profile, 0o700); err != nil {
		profile = ""
	}
	args := []string{
		"--app=" + url,
		"--class=vamp-control",
		"--no-first-run",
		"--no-default-browser-check",
		"--disable-background-mode",
		"--disable-sync",
		"--disable-features=Translate,MediaRouter,CrashRestoreBubble",
		"--hide-crash-restore-bubble",
		"--window-size=1440,900",
	}
	if profile != "" {
		args = append(args, "--user-data-dir="+profile)
	}
	cmd := exec.Command(browser, args...)
	cmd.Stdout = io.Discard
	cmd.Stderr = io.Discard
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return nil, false, fmt.Errorf("could not open the app window: %w", err)
	}
	go func() {
		// Reap the window's process group when it exits so no helper lingers.
		_ = cmd.Wait()
		if cmd.Process != nil {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)
		}
	}()
	// Give an immediate start failure a chance to surface.
	time.Sleep(150 * time.Millisecond)
	return cmd, false, nil
}

func findChromium() string {
	var candidates []string
	for _, env := range []string{"VAMP_BROWSER", "CHROME_PATH", "CHROMIUM_PATH"} {
		if value := strings.TrimSpace(os.Getenv(env)); value != "" {
			candidates = append(candidates, value)
		}
	}
	names := []string{
		"chromium", "chromium-browser", "google-chrome-stable", "google-chrome",
		"brave-browser", "brave", "microsoft-edge-stable", "vivaldi-stable",
		"/usr/bin/chromium", "/usr/bin/chromium-browser", "/snap/bin/chromium",
		"/opt/google/chrome/google-chrome",
	}
	candidates = append(candidates, names...)
	if runtime.GOOS == "darwin" {
		candidates = append(candidates,
			"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
			"/Applications/Chromium.app/Contents/MacOS/Chromium",
			"/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
			"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
		)
	}
	seen := map[string]bool{}
	for _, candidate := range candidates {
		if candidate == "" || seen[candidate] {
			continue
		}
		seen[candidate] = true
		if path, err := exec.LookPath(candidate); err == nil {
			return path
		}
		if info, err := os.Stat(candidate); err == nil && !info.IsDir() {
			return candidate
		}
	}
	return ""
}

func openDefaultBrowser(url string) error {
	if runtime.GOOS == "darwin" {
		return exec.Command("open", url).Start()
	}
	if _, err := exec.LookPath("xdg-open"); err == nil {
		cmd := exec.Command("xdg-open", url)
		cmd.Stdout = io.Discard
		cmd.Stderr = io.Discard
		return cmd.Start()
	}
	if _, err := exec.LookPath("gio"); err == nil {
		return exec.Command("gio", "open", url).Start()
	}
	return errors.New("no browser launcher found (install xdg-utils or chromium)")
}
