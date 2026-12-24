package auth

import (
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// keyServer serves a key set holding the named key ids and counts the fetches.
type keyServer struct {
	mu      sync.Mutex
	kids    []string
	down    bool
	hold    chan struct{} // when set, a fetch waits for it
	fetches atomic.Int32
}

func (s *keyServer) set(down bool, kids ...string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.down, s.kids = down, kids
}

func (s *keyServer) ServeHTTP(w http.ResponseWriter, _ *http.Request) {
	s.fetches.Add(1)
	if s.hold != nil {
		<-s.hold
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.down {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	var keys []string
	modulus := base64.RawURLEncoding.EncodeToString([]byte(strings.Repeat("\xab", 256)))
	for _, kid := range s.kids {
		keys = append(keys, fmt.Sprintf(`{"kty":"RSA","kid":%q,"n":%q,"e":"AQAB"}`, kid, modulus))
	}
	_, _ = io.WriteString(w, `{"keys":[`+strings.Join(keys, ",")+`]}`)
}

func newLimitedCache(t *testing.T, server *keyServer) (*jwksCache, *time.Time) {
	t.Helper()
	srv := httptest.NewServer(server)
	t.Cleanup(srv.Close)
	now := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	cache := newJWKSCache(srv.URL)
	cache.now = func() time.Time { return now }
	return cache, &now
}

func TestJWKS_UnknownKidsFetchAtMostOncePerWindow(t *testing.T) {
	server := &keyServer{kids: []string{"old"}}
	cache, now := newLimitedCache(t, server)
	ctx := context.Background()
	_, err := cache.getKey(ctx, "old")
	require.NoError(t, err)

	for i := 0; i < 200; i++ {
		_, err := cache.getKey(ctx, fmt.Sprintf("made-up-%d", i))
		assert.ErrorContains(t, err, "unknown signing key")
	}
	assert.EqualValues(t, 2, server.fetches.Load(), "the priming fetch and one for the unknown ids")

	*now = now.Add(9 * time.Second)
	_, _ = cache.getKey(ctx, "still-inside")
	assert.EqualValues(t, 2, server.fetches.Load())

	*now = now.Add(time.Second)
	_, _ = cache.getKey(ctx, "next-window")
	assert.EqualValues(t, 3, server.fetches.Load())
}

func TestJWKS_RotationIsPickedUpAfterAFlood(t *testing.T) {
	server := &keyServer{kids: []string{"old"}}
	cache, now := newLimitedCache(t, server)
	ctx := context.Background()
	_, err := cache.getKey(ctx, "old")
	require.NoError(t, err)
	_, _ = cache.getKey(ctx, "made-up")

	server.set(false, "new")
	_, err = cache.getKey(ctx, "new")
	assert.Error(t, err, "inside the window")
	_, err = cache.getKey(ctx, "old")
	assert.NoError(t, err, "a known key is served without a fetch")

	*now = now.Add(10 * time.Second)
	_, err = cache.getKey(ctx, "new")
	assert.NoError(t, err)
}

func TestJWKS_RequestsThatArriveTogetherShareOneFetch(t *testing.T) {
	server := &keyServer{kids: []string{"k"}, hold: make(chan struct{})}
	cache, _ := newLimitedCache(t, server)

	var wg sync.WaitGroup
	errs := make(chan error, 50)
	for i := 0; i < 50; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, err := cache.getKey(context.Background(), "k")
			errs <- err
		}()
	}
	require.Eventually(t, func() bool { return server.fetches.Load() == 1 }, time.Second, time.Millisecond)
	// Give the others time to arrive while the fetch is held open.
	time.Sleep(100 * time.Millisecond)
	close(server.hold)
	wg.Wait()
	close(errs)

	for err := range errs {
		assert.NoError(t, err)
	}
	assert.EqualValues(t, 1, server.fetches.Load())
}

func TestJWKS_ACallerThatLeavesDoesNotFailTheSharedFetch(t *testing.T) {
	server := &keyServer{kids: []string{"k"}, hold: make(chan struct{})}
	cache, _ := newLimitedCache(t, server)
	gone, cancel := context.WithCancel(context.Background())

	first := make(chan error)
	go func() {
		_, err := cache.getKey(gone, "k")
		first <- err
	}()
	require.Eventually(t, func() bool { return server.fetches.Load() == 1 }, time.Second, time.Millisecond)
	cancel()
	assert.Error(t, <-first)

	second := make(chan error)
	go func() {
		_, err := cache.getKey(context.Background(), "k")
		second <- err
	}()
	close(server.hold)

	assert.NoError(t, <-second)
	assert.EqualValues(t, 1, server.fetches.Load())
}

func TestJWKS_AFailedFetchIsNotRepeatedAtOnceAndKeepsTheOldKeys(t *testing.T) {
	server := &keyServer{kids: []string{"k"}}
	cache, now := newLimitedCache(t, server)
	ctx := context.Background()
	_, err := cache.getKey(ctx, "k")
	require.NoError(t, err)

	server.set(true)
	*now = now.Add(jwksCacheTTL)
	for i := 0; i < 20; i++ {
		_, err = cache.getKey(ctx, "k")
		assert.NoError(t, err, "the stale key is served")
	}
	assert.EqualValues(t, 2, server.fetches.Load())

	// R7-7: the server is back (or was only starting): one second is enough.
	server.set(false, "k", "new")
	*now = now.Add(time.Second)
	_, err = cache.getKey(ctx, "new")
	assert.NoError(t, err)
}

func TestJWKS_InsideTheWaitAfterAFailedFetchTheReasonIsTheFetch(t *testing.T) {
	server := &keyServer{kids: []string{"k"}, down: true}
	cache, _ := newLimitedCache(t, server)
	ctx := context.Background()

	for i := 0; i < 2; i++ {
		_, err := cache.getKey(ctx, "k")
		assert.ErrorContains(t, err, "cannot fetch JWKS")
	}
	assert.EqualValues(t, 1, server.fetches.Load())
}