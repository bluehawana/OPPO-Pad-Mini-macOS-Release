// SPDX-License-Identifier: BSD-2-Clause-Patent

// remoteos-host keeps shell sessions alive on a Mac and serves a touch-friendly
// terminal to a browser on any tablet.
//
// By default it listens on this machine only. With --tailnet it joins your
// tailnet as its own device and admits only the account that owns that device.
package main

import (
	"context"
	"embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/coder/websocket"
	"tailscale.com/client/local"
	"tailscale.com/tsnet"
)

//go:embed web
var webFS embed.FS

type server struct {
	mgr  *Manager
	desk *Desk
	// lc is set in tailnet mode and identifies each caller.
	lc *local.Client
	// hosts are the Host header values this server answers to.
	hosts func() []string
}

type ctxKey int

const callerKey ctxKey = 0

func main() {
	listen := flag.String("listen", "127.0.0.1:7420", "listen on this local address (ignored with --tailnet)")
	tailnet := flag.Bool("tailnet", false, "join the tailnet as its own device and serve HTTPS there")
	hostname := flag.String("hostname", "remoteos", "tailnet device name for --tailnet")
	stateDir := flag.String("state-dir", "", "keep the tailnet identity below this folder (default: ~/Library/Application Support/remoteos/tsnet)")
	maxSessions := flag.Int("max-sessions", 16, "refuse new sessions once this many are alive")
	capture := flag.String("capture", "", "path of the remoteos-capture helper (default: next to this program)")
	deskFPS := flag.Int("desk-fps", 30, "desktop stream frames per second")
	deskBitrate := flag.Int("desk-bitrate", 8000000, "desktop stream bits per second")
	deskWidth := flag.Int("desk-width", 2800, "desktop stream width limit in pixels")
	deskArrange := flag.String("desk-arrange", "mirror", "virtual display sized to the viewer: mirror (every screen shows it), extend (extra screen), or off (stream the Mac's own screen)")
	flag.Parse()

	if *deskArrange != "mirror" && *deskArrange != "extend" && *deskArrange != "off" {
		log.Fatal("--desk-arrange must be mirror, extend or off")
	}
	s := &server{mgr: NewManager(*maxSessions), desk: NewDesk(*capture, *deskFPS, *deskBitrate, *deskWidth, *deskArrange)}
	mux := http.NewServeMux()
	web, _ := fs.Sub(webFS, "web")
	mux.Handle("GET /", http.FileServerFS(web))
	mux.HandleFunc("GET /api/whoami", s.whoami)
	mux.HandleFunc("GET /api/sessions", s.listSessions)
	mux.HandleFunc("POST /api/sessions", s.createSession)
	mux.HandleFunc("DELETE /api/sessions/{id}", s.killSession)
	mux.HandleFunc("GET /ws", s.attach)
	mux.HandleFunc("GET /desk", s.deskWS)
	handler := s.guard(mux)

	var ln net.Listener
	if *tailnet {
		dir := *stateDir
		if dir == "" {
			dir = filepath.Join(homeDir(), "Library", "Application Support", "remoteos", "tsnet")
		}
		if err := os.MkdirAll(dir, 0o700); err != nil {
			log.Fatal(err)
		}
		ts := &tsnet.Server{Hostname: *hostname, Dir: dir, Logf: func(string, ...any) {}, UserLogf: log.Printf}
		defer ts.Close()
		log.Printf("joining the tailnet as %q; a sign-in link is printed below if this device is new", *hostname)
		if _, err := ts.Up(context.Background()); err != nil {
			log.Fatal(err)
		}
		lc, err := ts.LocalClient()
		if err != nil {
			log.Fatal(err)
		}
		s.lc = lc
		domains := ts.CertDomains()
		if len(domains) == 0 {
			log.Fatal("this tailnet has no HTTPS certificates; turn on MagicDNS and HTTPS in the Tailscale admin console")
		}
		s.hosts = func() []string { return domains }
		ln, err = ts.ListenTLS("tcp", ":443")
		if err != nil {
			log.Fatal(err)
		}
		log.Printf("open https://%s on a device in the same tailnet", domains[0])
	} else {
		host, port, err := net.SplitHostPort(*listen)
		if err != nil {
			log.Fatal(err)
		}
		if ip := net.ParseIP(host); host != "localhost" && (ip == nil || !ip.IsLoopback()) {
			log.Fatal("--listen accepts only a loopback address, because local mode has no sign-in; use --tailnet to reach it from other devices")
		}
		s.hosts = func() []string { return []string{"127.0.0.1:" + port, "localhost:" + port, "[::1]:" + port} }
		ln, err = net.Listen("tcp", *listen)
		if err != nil {
			log.Fatal(err)
		}
		log.Printf("open http://%s (this machine only)", ln.Addr())
	}

	srv := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		sig := make(chan os.Signal, 1)
		signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
		<-sig
		log.Print("stopping; ending all sessions and desktop capture")
		s.mgr.CloseAll()
		s.desk.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	}()
	if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}

// guard rejects requests for another host name (DNS rebinding), requests sent
// by another website, and in tailnet mode every caller but the device's owner.
func (s *server) guard(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		okHost := false
		for _, h := range s.hosts() {
			if strings.EqualFold(r.Host, h) {
				okHost = true
			}
		}
		if !okHost {
			http.Error(w, "unknown host", http.StatusForbidden)
			return
		}
		if o := r.Header.Get("Origin"); o != "" {
			u, err := url.Parse(o)
			if err != nil || !strings.EqualFold(u.Host, r.Host) {
				http.Error(w, "cross-site request refused", http.StatusForbidden)
				return
			}
		} else if r.Method != http.MethodGet && r.Method != http.MethodHead {
			if r.Header.Get("Sec-Fetch-Site") != "" && r.Header.Get("Sec-Fetch-Site") != "same-origin" {
				http.Error(w, "cross-site request refused", http.StatusForbidden)
				return
			}
		}
		caller := "local user"
		if s.lc != nil {
			who, err := s.lc.WhoIs(r.Context(), r.RemoteAddr)
			if err != nil || who.UserProfile == nil || who.Node == nil {
				http.Error(w, "caller not identified", http.StatusForbidden)
				return
			}
			st, err := s.lc.StatusWithoutPeers(r.Context())
			if err != nil || st.Self == nil {
				http.Error(w, "host identity unavailable", http.StatusServiceUnavailable)
				return
			}
			if who.Node.IsTagged() || who.UserProfile.ID != st.Self.UserID {
				log.Printf("refused %s (%s): not the owner of this device", who.UserProfile.LoginName, r.RemoteAddr)
				http.Error(w, "only the owner of this device may connect", http.StatusForbidden)
				return
			}
			caller = who.UserProfile.LoginName
		}
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'")
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), callerKey, caller)))
	})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func (s *server) whoami(w http.ResponseWriter, r *http.Request) {
	host, _ := os.Hostname()
	writeJSON(w, 200, map[string]any{"caller": r.Context().Value(callerKey), "host": host, "tailnet": s.lc != nil})
}

func (s *server) listSessions(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, 200, s.mgr.List())
}

func (s *server) createSession(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Name string `json:"name"`
		Cwd  string `json:"cwd"`
	}
	if !strings.HasPrefix(r.Header.Get("Content-Type"), "application/json") {
		http.Error(w, "send JSON", http.StatusUnsupportedMediaType)
		return
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	if strings.HasPrefix(req.Cwd, "~") {
		req.Cwd = filepath.Join(homeDir(), strings.TrimPrefix(req.Cwd, "~"))
	}
	if len(req.Name) > 60 {
		req.Name = req.Name[:60]
	}
	sess, err := s.mgr.Create(strings.TrimSpace(req.Name), req.Cwd)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	log.Printf("%v started session %s (%s) in %s", r.Context().Value(callerKey), sess.ID, sess.Name, sess.Cwd)
	writeJSON(w, http.StatusCreated, sess.Info())
}

func (s *server) killSession(w http.ResponseWriter, r *http.Request) {
	sess := s.mgr.Get(r.PathValue("id"))
	if sess == nil {
		http.Error(w, "no such session", http.StatusNotFound)
		return
	}
	sess.Kill()
	log.Printf("%v ended session %s", r.Context().Value(callerKey), sess.ID)
	w.WriteHeader(http.StatusNoContent)
}

// attach connects one device to a session. Binary frames carry terminal bytes
// in both directions; a text frame from the device is a JSON control message.
func (s *server) attach(w http.ResponseWriter, r *http.Request) {
	sess := s.mgr.Get(r.URL.Query().Get("session"))
	if sess == nil {
		http.Error(w, "no such session", http.StatusNotFound)
		return
	}
	c, err := websocket.Accept(w, r, nil) // same-origin only by default
	if err != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(1 << 20)

	replay, ch, ok := sess.Attach()
	if !ok {
		c.Close(websocket.StatusGoingAway, "session ended")
		return
	}
	defer sess.Detach(ch)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	go func() {
		defer cancel()
		for {
			typ, data, err := c.Read(ctx)
			if err != nil {
				return
			}
			if typ == websocket.MessageBinary {
				if sess.Write(data) != nil {
					return
				}
				continue
			}
			var msg struct {
				Type string `json:"type"`
				Cols uint16 `json:"cols"`
				Rows uint16 `json:"rows"`
			}
			if json.Unmarshal(data, &msg) == nil && msg.Type == "resize" {
				sess.Resize(msg.Cols, msg.Rows)
			}
		}
	}()

	write := func(p []byte) error {
		wctx, wcancel := context.WithTimeout(ctx, 15*time.Second)
		defer wcancel()
		return c.Write(wctx, websocket.MessageBinary, p)
	}
	if len(replay) > 0 {
		if write(replay) != nil {
			return
		}
	}
	ping := time.NewTicker(20 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ping.C:
			pctx, pcancel := context.WithTimeout(ctx, 10*time.Second)
			err := c.Ping(pctx)
			pcancel()
			if err != nil {
				return
			}
		case chunk, open := <-ch:
			if !open {
				reason := "reattach"
				if sess.Info().Exited {
					reason = "session ended"
				}
				c.Close(websocket.StatusNormalClosure, reason)
				return
			}
			if write(chunk) != nil {
				return
			}
		}
	}
}

func init() {
	flag.Usage = func() {
		fmt.Fprintf(os.Stderr, "remoteos-host keeps shell sessions on this Mac and serves them to a browser.\n\nUsage: remoteos-host [flags]\n\n")
		flag.PrintDefaults()
	}
}
