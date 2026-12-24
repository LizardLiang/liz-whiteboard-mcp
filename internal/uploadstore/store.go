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
// Each entry is bound to one user and one board and is taken at most once. The
// id is a 32-byte random value, which is the capability for the PUT route:
// knowing it is the only credential there.
//
// Lifetime: an entry that has not been PUT lives PendingTTL from creation. A
// PUT that starts claims the entry and restarts its clock: from then on it
// lives TTL from the start of that PUT. A PUT that fails returns the entry to
// its original pending expiry.
//
// Memory bound: pending entries hold no bytes, so they count against two
// count caps only: MaxPerUser per user and MaxEntries overall, which bounds the
// map. Bytes are bounded by ByteBudget, and each user's part of it by
// UserByteBudget: an entry that is receiving a body counts MaxBytes, a ready
// entry counts len(data), and BeginPut refuses with ErrBudget or ErrUserBudget
// when the claim would pass one. Nothing that is held is dropped to make room.
// The stored bytes therefore
// never pass ByteBudget: FinishPut keeps an exact-size copy, so spare capacity
// from a body of unknown length is not retained. Reading such a body with
// growth, and that copy, can hold about twice its size in memory for a moment,
// so the transient peak is up to 2 x ByteBudget. Create and Sweep delete every expired entry,
// and a lookup deletes the expired entry it names. The server runs Sweep on a
// timer.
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
	// PendingTTL is how long an entry lives from creation while no PUT has
	// started. It is short because the client PUTs right after create.
	PendingTTL = 2 * time.Minute
	// TTL is how long an entry lives from the start of its PUT.
	TTL = 10 * time.Minute
	// MaxBytes is the largest upload; it mirrors the app's 10 MiB image cap.
	MaxBytes = imagefetch.MaxBytes
	// ByteBudget caps the bytes held, or being received, across all users.
	ByteBudget = 12 * MaxBytes
	// UserByteBudget caps one user's part of ByteBudget, so that no one user,
	// and no two together, can leave the others without room.
	UserByteBudget = 4 * MaxBytes
	// ReservedBytes is the part of ByteBudget only a user who holds no bytes yet
	// can use, so that filling it takes a user for each file in it.
	ReservedBytes = 8 * MaxBytes
	// MaxEntries caps the entries held at once, across all users. It bounds
	// the map; bytes are bounded by ByteBudget.
	MaxEntries = 256
	// ReservedEntries is the part of MaxEntries only a user with no entry can use.
	ReservedEntries = MaxEntries / 2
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
	// ErrFull: the store is at MaxEntries, or the user is at MaxPerUser, or has an
	// entry while only ReservedEntries are left.
	ErrFull = errors.New("too many pending uploads")
	// ErrBudget: the files held and being received leave no room under ByteBudget,
	// or only the ReservedBytes, and the user holds some already.
	ErrBudget = errors.New("upload memory is full")
	// ErrUserBudget: the user's own files and uploads in progress leave no room
	// under UserByteBudget.
	ErrUserBudget = errors.New("upload memory for this user is full")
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
	pendingExpires  time.Time // expiry while no PUT holds the entry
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
	if len(s.entries) >= MaxEntries {
		return "", time.Time{}, ErrFull
	}
	owned := 0
	for _, e := range s.entries {
		if e.userID == userID {
			owned++
		}
	}
	if owned >= MaxPerUser || (owned > 0 && len(s.entries) >= MaxEntries-ReservedEntries) {
		return "", time.Time{}, ErrFull
	}
	expires := s.now().Add(PendingTTL)
	s.entries[id] = &entry{userID: userID, boardID: boardID, expires: expires, pendingExpires: expires}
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

// bytesLocked returns the bytes held or reserved, by everyone and by userID:
// MaxBytes for each receiving entry and len(data) for each ready one. The
// caller holds s.mu.
func (s *Store) bytesLocked(userID string) (total, owned int) {
	for _, e := range s.entries {
		n := 0
		switch e.state {
		case stateReceiving:
			n = MaxBytes
		case stateReady:
			n = len(e.data)
		}
		total += n
		if e.userID == userID {
			owned += n
		}
	}
	return total, owned
}

// release returns a receiving entry to pending, with its pending expiry.
func (e *entry) release() {
	e.state = statePending
	e.expires = e.pendingExpires
}

// BeginPut claims the entry for one PUT, before the body is read, so a second
// PUT to the same id is refused with ErrAlreadyPut while the first is running.
// It returns ErrUserBudget when MaxBytes more would pass the user's
// UserByteBudget, and ErrBudget when it would pass ByteBudget (or, for a user who
// holds bytes already, use the ReservedBytes); either leaves the
// entry pending with a fresh PendingTTL. Expired entries are swept first. Call
// FinishPut or AbortPut afterwards.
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
	s.sweepLocked()
	total, owned := s.bytesLocked(e.userID)
	var refused error
	switch {
	case owned+MaxBytes > UserByteBudget:
		refused = ErrUserBudget
	case total+MaxBytes > ByteBudget, owned > 0 && total+MaxBytes > ByteBudget-ReservedBytes:
		refused = ErrBudget
	}
	if refused != nil {
		// The client is told to retry, so the entry must outlive the wait.
		e.pendingExpires = s.now().Add(PendingTTL)
		e.expires = e.pendingExpires
		return refused
	}
	e.state = stateReceiving
	e.expires = s.now().Add(TTL)
	return nil
}

// AbortPut releases a claim made by BeginPut, so the client can PUT again.
func (s *Store) AbortPut(id string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if e, ok := s.lookupLocked(id); ok && e.state == stateReceiving {
		e.release()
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
		e.release()
		return ErrEmpty
	}
	if len(data) > MaxBytes {
		e.release()
		return ErrTooLarge
	}
	if cap(data) > len(data) {
		data = append(make([]byte, 0, len(data)), data...)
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
