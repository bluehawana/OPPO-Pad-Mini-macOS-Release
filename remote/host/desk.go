// SPDX-License-Identifier: BSD-2-Clause-Patent
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"time"

	"github.com/coder/websocket"
)

const (
	msgVideo  = 1
	msgJSON   = 2
	msgConfig = 3
	// deskGrace is how long capture keeps running after the last viewer leaves,
	// so a network switch does not restart it.
	deskGrace = 20 * time.Second
)

type deskMsg struct {
	kind  byte
	flags byte
	data  []byte // ready to send: text for msgJSON, framed binary otherwise
}

type viewer struct {
	ch      chan deskMsg
	needKey bool
}

// Desk runs the capture helper while someone is watching and fans its output
// out to every viewer.
// geom is the screen a viewer asks for, in points. Zero means the Mac's own screen.
type geom struct{ w, h int }

type Desk struct {
	path    string
	args    []string
	arrange string // mirror, extend, or off (never create a virtual display)

	mu       sync.Mutex
	cmd      *exec.Cmd
	done     chan struct{}
	geom     geom
	stdin    io.WriteCloser
	viewers  map[*viewer]struct{}
	info     []byte
	config   []byte
	stop     *time.Timer
	lastKey  time.Time
	lastFail string
}

func NewDesk(path string, fps, bitrate, maxWidth int, arrange string) *Desk {
	if path == "" {
		if exe, err := os.Executable(); err == nil {
			path = filepath.Join(filepath.Dir(exe), "remoteos-capture")
		}
	}
	return &Desk{path: path, arrange: arrange, viewers: map[*viewer]struct{}{},
		args: []string{"--fps", strconv.Itoa(fps), "--bitrate", strconv.Itoa(bitrate), "--max-width", strconv.Itoa(maxWidth)}}
}

func (d *Desk) startLocked() error {
	if d.cmd != nil {
		return nil
	}
	if _, err := os.Stat(d.path); err != nil {
		return errors.New("the capture helper is missing; build it with remote/host/build.sh")
	}
	args := d.args
	if d.geom.w > 0 && d.arrange != "off" {
		args = append(append([]string{}, args...), "--virtual", fmt.Sprintf("%dx%d", d.geom.w, d.geom.h), "--arrange", d.arrange)
	}
	cmd := exec.Command(d.path, args...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan struct{})
	d.cmd, d.stdin, d.done, d.info, d.config, d.lastFail = cmd, stdin, done, nil, nil, ""
	log.Printf("desktop capture started (pid %d) %v", cmd.Process.Pid, args)
	go d.pump(cmd, stdout, done)
	return nil
}

func frame(kind, flags byte, pts uint64, payload []byte) []byte {
	b := make([]byte, 10+len(payload))
	b[0], b[1] = kind, flags
	binary.BigEndian.PutUint64(b[2:], pts)
	copy(b[10:], payload)
	return b
}

func (d *Desk) pump(cmd *exec.Cmd, r io.Reader, done chan struct{}) {
	defer close(done)
	br := bufio.NewReaderSize(r, 1<<20)
	hdr := make([]byte, 16)
	for {
		if _, err := io.ReadFull(br, hdr); err != nil {
			break
		}
		n := binary.BigEndian.Uint32(hdr[4:8])
		if n > 32<<20 {
			break
		}
		payload := make([]byte, n)
		if _, err := io.ReadFull(br, payload); err != nil {
			break
		}
		kind, flags, pts := hdr[0], hdr[1], binary.BigEndian.Uint64(hdr[8:16])
		d.mu.Lock()
		switch kind {
		case msgJSON:
			var m struct {
				Type    string `json:"type"`
				Message string `json:"message"`
			}
			_ = json.Unmarshal(payload, &m)
			if m.Type == "error" {
				d.lastFail = m.Message
			} else {
				d.info = payload
			}
			d.broadcastLocked(deskMsg{kind: msgJSON, data: payload})
		case msgConfig:
			d.config = frame(msgConfig, 0, 0, payload)
			d.broadcastLocked(deskMsg{kind: msgConfig, data: d.config})
		case msgVideo:
			d.broadcastLocked(deskMsg{kind: msgVideo, flags: flags, data: frame(msgVideo, flags, pts, payload)})
		}
		d.mu.Unlock()
	}
	_ = cmd.Wait()
	d.mu.Lock()
	if d.cmd == cmd {
		d.cmd, d.stdin = nil, nil
		for v := range d.viewers {
			delete(d.viewers, v)
			close(v.ch)
		}
	}
	d.mu.Unlock()
	log.Printf("desktop capture stopped")
}

func (d *Desk) broadcastLocked(m deskMsg) {
	askKey := false
	for v := range d.viewers {
		if m.kind == msgVideo {
			if v.needKey && m.flags&1 == 0 {
				continue
			}
			v.needKey = false
		}
		select {
		case v.ch <- m:
		default:
			// The viewer is behind. Skip ahead to the next keyframe rather than queue stale frames.
			if m.kind == msgVideo {
				v.needKey = true
				askKey = true
			}
		}
	}
	if askKey {
		d.keyframeLocked()
	}
}

func (d *Desk) keyframeLocked() {
	if d.stdin == nil || time.Since(d.lastKey) < 500*time.Millisecond {
		return
	}
	d.lastKey = time.Now()
	_, _ = io.WriteString(d.stdin, "{\"t\":\"keyframe\"}\n")
}

// Attach adds a viewer and starts capture if needed. The screen size a viewer
// asks for is used when it is the only viewer; a second viewer shares the
// screen that is already there, so two devices do not fight over it.
func (d *Desk) Attach(g geom) (*viewer, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.stop != nil {
		d.stop.Stop()
		d.stop = nil
	}
	if d.cmd != nil && len(d.viewers) == 0 && g != d.geom {
		done := d.done
		d.stopLocked()
		d.mu.Unlock()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
		}
		d.mu.Lock()
	}
	if d.cmd == nil {
		d.geom = g
	}
	if err := d.startLocked(); err != nil {
		return nil, err
	}
	v := &viewer{ch: make(chan deskMsg, 90), needKey: true}
	if d.info != nil {
		v.ch <- deskMsg{kind: msgJSON, data: d.info}
	}
	if d.config != nil {
		v.ch <- deskMsg{kind: msgConfig, data: d.config}
	}
	d.viewers[v] = struct{}{}
	d.lastKey = time.Time{}
	d.keyframeLocked()
	return v, nil
}

func (d *Desk) Detach(v *viewer) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if _, ok := d.viewers[v]; ok {
		delete(d.viewers, v)
		close(v.ch)
	}
	if d.stdin != nil {
		_, _ = io.WriteString(d.stdin, "{\"t\":\"release\"}\n")
	}
	if len(d.viewers) == 0 && d.cmd != nil && d.stop == nil {
		d.stop = time.AfterFunc(deskGrace, func() {
			d.mu.Lock()
			defer d.mu.Unlock()
			d.stop = nil
			if len(d.viewers) == 0 {
				d.stopLocked()
			}
		})
	}
}

func (d *Desk) stopLocked() {
	if d.stdin != nil {
		_ = d.stdin.Close() // the helper releases held buttons and exits on end of input
	}
	if cmd := d.cmd; cmd != nil && cmd.Process != nil {
		time.AfterFunc(2*time.Second, func() { _ = cmd.Process.Kill() })
	}
}

// Close stops capture when the host stops.
func (d *Desk) Close() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.stopLocked()
}

// Send passes one input command from a viewer to the helper.
func (d *Desk) Send(cmd []byte) {
	if len(cmd) > 8192 || !json.Valid(cmd) {
		return
	}
	var line bytes.Buffer
	if json.Compact(&line, cmd) != nil {
		return
	}
	line.WriteByte('\n')
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.stdin != nil {
		_, _ = d.stdin.Write(line.Bytes())
	}
}

func (d *Desk) failure() string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.lastFail
}

// deskWS streams the desktop to one browser. Binary frames from the server are
// kind(1) flags(1) pts(8) payload; text frames are JSON. Text frames from the
// browser are input commands.
func (s *server) deskWS(w http.ResponseWriter, r *http.Request) {
	c, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(64 << 10)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	sendErr := func(msg string) {
		b, _ := json.Marshal(map[string]string{"type": "error", "message": msg})
		wctx, wc := context.WithTimeout(ctx, 5*time.Second)
		_ = c.Write(wctx, websocket.MessageText, b)
		wc()
		c.Close(websocket.StatusInternalError, "capture failed")
	}
	var g geom
	q := r.URL.Query()
	if w, _ := strconv.Atoi(q.Get("w")); w >= 480 && w <= 3840 {
		if h, _ := strconv.Atoi(q.Get("h")); h >= 320 && h <= 2400 {
			g = geom{w / 2 * 2, h / 2 * 2}
		}
	}
	v, err := s.desk.Attach(g)
	if err != nil {
		sendErr(err.Error())
		return
	}
	defer s.desk.Detach(v)
	log.Printf("%v is viewing the desktop", r.Context().Value(callerKey))

	go func() {
		defer cancel()
		for {
			typ, data, err := c.Read(ctx)
			if err != nil {
				return
			}
			if typ == websocket.MessageText {
				s.desk.Send(data)
			}
		}
	}()

	ping := time.NewTicker(20 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ping.C:
			pctx, pc := context.WithTimeout(ctx, 10*time.Second)
			err := c.Ping(pctx)
			pc()
			if err != nil {
				return
			}
		case m, open := <-v.ch:
			if !open {
				msg := s.desk.failure()
				if msg == "" {
					msg = "screen capture stopped"
				}
				sendErr(msg)
				return
			}
			typ := websocket.MessageBinary
			if m.kind == msgJSON {
				typ = websocket.MessageText
			}
			wctx, wc := context.WithTimeout(ctx, 15*time.Second)
			err := c.Write(wctx, typ, m.data)
			wc()
			if err != nil {
				return
			}
		}
	}
}
