// SPDX-License-Identifier: BSD-2-Clause-Patent
package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"os"
	"os/exec"
	"os/user"
	"sort"
	"sync"
	"time"

	"github.com/creack/pty"
)

// replayLimit is how much recent output a session keeps for a device that
// attaches later.
const replayLimit = 512 * 1024

// Session is one shell that lives on the host. Devices attach and detach; the
// shell and its recent output stay.
type Session struct {
	ID      string    `json:"id"`
	Name    string    `json:"name"`
	Cwd     string    `json:"cwd"`
	Created time.Time `json:"created"`

	mu      sync.Mutex
	ptmx    *os.File
	cmd     *exec.Cmd
	replay  []byte
	subs    map[chan []byte]struct{}
	exited  bool
	cols    uint16
	rows    uint16
	lastOut time.Time
}

// SessionInfo is the JSON view of a session.
type SessionInfo struct {
	ID       string    `json:"id"`
	Name     string    `json:"name"`
	Cwd      string    `json:"cwd"`
	Created  time.Time `json:"created"`
	LastOut  time.Time `json:"lastOutput"`
	Attached int       `json:"attached"`
	Exited   bool      `json:"exited"`
}

// Manager holds every session of the host.
type Manager struct {
	mu       sync.Mutex
	sessions map[string]*Session
	max      int
}

func NewManager(max int) *Manager {
	return &Manager{sessions: map[string]*Session{}, max: max}
}

func loginShell() string {
	if s := os.Getenv("SHELL"); s != "" {
		return s
	}
	return "/bin/zsh"
}

func homeDir() string {
	if u, err := user.Current(); err == nil && u.HomeDir != "" {
		return u.HomeDir
	}
	return "/"
}

func newID() string {
	b := make([]byte, 6)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// Create starts a login shell in cwd.
func (m *Manager) Create(name, cwd string) (*Session, error) {
	if cwd == "" {
		cwd = homeDir()
	}
	if st, err := os.Stat(cwd); err != nil || !st.IsDir() {
		return nil, errors.New("folder does not exist: " + cwd)
	}
	m.mu.Lock()
	if len(m.sessions) >= m.max {
		m.mu.Unlock()
		return nil, errors.New("session limit reached; end one first")
	}
	m.mu.Unlock()

	cmd := exec.Command(loginShell(), "-l")
	cmd.Dir = cwd
	cmd.Env = append(os.Environ(), "TERM=xterm-256color", "COLORTERM=truecolor", "REMOTEOS=1")
	ptmx, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: 80, Rows: 24})
	if err != nil {
		return nil, err
	}
	s := &Session{
		ID: newID(), Name: name, Cwd: cwd, Created: time.Now(),
		ptmx: ptmx, cmd: cmd, subs: map[chan []byte]struct{}{},
		cols: 80, rows: 24, lastOut: time.Now(),
	}
	if s.Name == "" {
		s.Name = "shell " + s.ID[:4]
	}
	m.mu.Lock()
	m.sessions[s.ID] = s
	m.mu.Unlock()
	go s.pump(func() {
		m.mu.Lock()
		delete(m.sessions, s.ID)
		m.mu.Unlock()
	})
	return s, nil
}

func (m *Manager) Get(id string) *Session {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.sessions[id]
}

func (m *Manager) List() []SessionInfo {
	m.mu.Lock()
	list := make([]*Session, 0, len(m.sessions))
	for _, s := range m.sessions {
		list = append(list, s)
	}
	m.mu.Unlock()
	out := make([]SessionInfo, 0, len(list))
	for _, s := range list {
		out = append(out, s.Info())
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Created.Before(out[j].Created) })
	return out
}

// CloseAll ends every session. Used when the host stops.
func (m *Manager) CloseAll() {
	m.mu.Lock()
	list := make([]*Session, 0, len(m.sessions))
	for _, s := range m.sessions {
		list = append(list, s)
	}
	m.mu.Unlock()
	for _, s := range list {
		s.Kill()
	}
}

func (s *Session) Info() SessionInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	return SessionInfo{ID: s.ID, Name: s.Name, Cwd: s.Cwd, Created: s.Created,
		LastOut: s.lastOut, Attached: len(s.subs), Exited: s.exited}
}

// pump copies shell output to the replay buffer and to attached devices.
func (s *Session) pump(onExit func()) {
	buf := make([]byte, 32*1024)
	for {
		n, err := s.ptmx.Read(buf)
		if n > 0 {
			chunk := append([]byte(nil), buf[:n]...)
			s.mu.Lock()
			s.replay = append(s.replay, chunk...)
			if len(s.replay) > replayLimit {
				cut := s.replay[len(s.replay)-replayLimit:]
				// Start the kept part on a line boundary so it does not begin mid-sequence.
				if i := bytes.IndexByte(cut, '\n'); i >= 0 && i < 4096 {
					cut = cut[i+1:]
				}
				s.replay = append([]byte(nil), cut...)
			}
			s.lastOut = time.Now()
			for ch := range s.subs {
				select {
				case ch <- chunk:
				default:
					// The device cannot keep up. Drop it; it reattaches and replays.
					delete(s.subs, ch)
					close(ch)
				}
			}
			s.mu.Unlock()
		}
		if err != nil {
			break
		}
	}
	_ = s.cmd.Wait()
	s.mu.Lock()
	s.exited = true
	for ch := range s.subs {
		delete(s.subs, ch)
		close(ch)
	}
	s.mu.Unlock()
	_ = s.ptmx.Close()
	onExit()
}

// Attach returns the output so far and a channel of what follows. The channel
// is closed when the shell ends or the device falls too far behind.
func (s *Session) Attach() (replay []byte, ch chan []byte, ok bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.exited {
		return nil, nil, false
	}
	ch = make(chan []byte, 512)
	s.subs[ch] = struct{}{}
	return append([]byte(nil), s.replay...), ch, true
}

func (s *Session) Detach(ch chan []byte) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.subs[ch]; ok {
		delete(s.subs, ch)
		close(ch)
	}
}

func (s *Session) Write(p []byte) error {
	_, err := s.ptmx.Write(p)
	return err
}

// Resize sets the terminal size. The device that resized last wins.
func (s *Session) Resize(cols, rows uint16) {
	if cols < 2 || rows < 2 || cols > 1000 || rows > 1000 {
		return
	}
	s.mu.Lock()
	changed := s.cols != cols || s.rows != rows
	s.cols, s.rows = cols, rows
	s.mu.Unlock()
	if changed {
		_ = pty.Setsize(s.ptmx, &pty.Winsize{Cols: cols, Rows: rows})
	}
}

// Kill ends the shell and everything it started in the foreground.
func (s *Session) Kill() {
	if s.cmd.Process != nil {
		_ = s.cmd.Process.Signal(os.Interrupt)
		_ = s.cmd.Process.Kill()
	}
	_ = s.ptmx.Close()
}
