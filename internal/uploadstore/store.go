// Package uploadstore holds image bytes that a client PUT to the MCP server
// out of band, until add_canvas_image takes them.
//
// Why it exists: add_canvas_image used to take only base64 or a public URL, so
// a local file had to pass through the model as text. Here the client sends the
// file with a plain HTTP PUT and the model only handles a short upload id.
//
// The store is in memory and local to one MCP process. A restart drops every
// pending upload; the client creates a new one.
//
// Each entry is bound to one user and one board, lives for TTL, accepts one
// PUT and is taken at most once. The id is a 32-byte random value, which is
// the capability for the PUT route: knowing it is the only credential there.
//
// Memory bound: at most MaxPending entries exist at once, at most MaxPerUser of
// them per user, and each holds at most MaxBytes. Worst case is therefore
// MaxPending x MaxBytes (320 MiB). Create and Sweep delete every expired
// entry, and a lookup deletes the expired entry it names. The server runs Sweep
// on a timer.
package uploadstore

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"sync"
	"time"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/imagefetch"
)

const (
	// TTL is how long an entry lives from creation, whether or not it holds bytes.
	TTL = 10 * time.Minute
	// MaxBytes is the largest upload; it mirrors the app's 10 MiB image cap.
	MaxBytes = imagefetch.MaxBytes
	// MaxPending caps the entries held at once, across all users.
	MaxPending = 32
	// MaxPerUser caps the entries one user holds at once.
	MaxPerUser = 8
)

var (
	// ErrNotFound: the id is unknown, expired, or already taken.
	ErrNotFound = errors.New("upload not found")
	// ErrAlreadyPut: the entry is receiving, or already holds, a file.
	ErrAlreadyPut = errors.New("upload already received")
	// ErrNotReady: no file has been PUT to the entry yet.
	ErrNotReady = errors.New("upload has no file yet")
	// ErrMismatch: the entry belongs to another user or board.
	ErrMismatch = errors.New("upload belongs to another user or board")
	// ErrTooLarge: the file is over MaxBytes.
	ErrTooLarge = errors.New("upload too large")
	// ErrEmpty: the file has no bytes.
	ErrEmpty = errors.New("upload is empty")
	// ErrFull: the store is at MaxPending, or the user is at MaxPerUser.
	ErrFull = errors.New("too many pending uploads")
)

type state int

const (
	statePending   state = iota // created, no PUT yet
	stateReceiving              // a PUT claimed it and is reading the body
	stateReady                  // bytes held
)

type entry struct {
	userID, boardID string
	expires         time.Time
	state           state
	data            []byte
}

// Store is a set of pending uploads. It is safe for concurrent use.
type Store struct {
	mu      sync.Mutex
	now     func() time.Time
	entries map[string]*entry
}

// New returns an empty Store that reads the real clock.
func New() *Store { return NewWithClock(time.Now) }

// NewWithClock returns an empty Store that reads time from now.
func NewWithClock(now func() time.Time) *Store {
	return &Store{now: now, entries: map[string]*entry{}}
}

// Default is the process-wide store used by the MCP server.
var Default = New()

// sweepLocked deletes every expired entry. The caller holds s.mu.
func (s *Store) sweepLocked() {
	now := s.now()
	for id, e := range s.entries {
		if !now.Before(e.expires) {
			delete(s.entries, id)
		}
	}
}

// Sweep deletes every expired entry and returns how many it deleted.
func (s *Store) Sweep() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	before := len(s.entries)
	s.sweepLocked()
	return before - len(s.entries)
}

// Len returns the number of entries held, expired ones included until swept.
func (s *Store) Len() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.entries)
}

// Create makes an entry bound to userID and boardID and returns its id and
// expiry. It returns ErrFull when a cap is reached.
func (s *Store) Create(userID, boardID string) (string, time.Time, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", time.Time{}, err
	}
	id := base64.RawURLEncoding.EncodeToString(buf)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked()
	if len(s.entries) >= MaxPending {
		return "", time.Time{}, ErrFull
	}
	owned := 0
	for _, e := range s.entries {
		if e.userID == userID {
			owned++
		}
	}
	if owned >= MaxPerUser {
		return "", time.Time{}, ErrFull
	}
	expires := s.now().Add(TTL)
	s.entries[id] = &entry{userID: userID, boardID: boardID, expires: expires}
	return id, expires, nil
}

// lookupLocked returns the live entry for id. The caller holds s.mu.
func (s *Store) lookupLocked(id string) (*entry, bool) {
	e, ok := s.entries[id]
	if !ok {
		return nil, false
	}
	if !s.now().Before(e.expires) {
		delete(s.entries, id)
		return nil, false
	}
	return e, true
}

// BeginPut claims the entry for one PUT, before the body is read, so a second
// PUT to the same id is refused with ErrAlreadyPut while the first is running.
// Call FinishPut or AbortPut afterwards.
func (s *Store) BeginPut(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	e, ok := s.lookupLocked(id)
	if !ok {
		return ErrNotFound
	}
	if e.state != statePending {
		return ErrAlreadyPut
	}
	e.state = stateReceiving
	return nil
}

// AbortPut releases a claim made by BeginPut, so the client can PUT again.
func (s *Store) AbortPut(id string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if e, ok := s.lookupLocked(id); ok && e.state == stateReceiving {
		e.state = statePending
	}
}

// FinishPut stores the bytes for an entry claimed by BeginPut. On ErrTooLarge
// or ErrEmpty the claim is released. On ErrNotFound the entry expired while the
// body was read.
func (s *Store) FinishPut(id string, data []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	e, ok := s.lookupLocked(id)
	if !ok {
		return ErrNotFound
	}
	if e.state != stateReceiving {
		return ErrAlreadyPut
	}
	if len(data) == 0 {
		e.state = statePending
		return ErrEmpty
	}
	if len(data) > MaxBytes {
		e.state = statePending
		return ErrTooLarge
	}
	e.data = data
	e.state = stateReady
	return nil
}

// Take returns the bytes for id and deletes the entry. It checks the binding
// first: on ErrMismatch the entry stays, so the owner can still use it. It
// returns ErrNotReady, and keeps the entry, when no file was PUT yet.
func (s *Store) Take(id, userID, boardID string) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	e, ok := s.lookupLocked(id)
	if !ok {
		return nil, ErrNotFound
	}
	userOK := subtle.ConstantTimeCompare([]byte(e.userID), []byte(userID)) == 1
	boardOK := subtle.ConstantTimeCompare([]byte(e.boardID), []byte(boardID)) == 1
	if !userOK || !boardOK {
		return nil, ErrMismatch
	}
	if e.state != stateReady {
		return nil, ErrNotReady
	}
	delete(s.entries, id)
	return e.data, nil
}
