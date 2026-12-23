package collabtoken

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Every reconnection of an app makes a new cache key, so a token that can no
// longer be used must leave the cache.
func TestGet_ForgetsTheTokensThatExpired(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		json.NewEncoder(w).Encode(collabTokenResponse{Token: "jwt", ExpiresIn: 120})
	}))
	defer server.Close()
	t.Setenv("COLLAB_TOKEN_URL", server.URL)
	user := t.Name()
	defer Flush(user)

	// 50 entries past their use, and one with less than the 30 s margin left.
	collabState.mu.Lock()
	for version := range 50 {
		collabState.tokens[fmt.Sprintf("%s\x00old\x00%d", user, version)] =
			collabCacheEntry{token: "old", expiresAt: time.Now().Add(-time.Hour)}
	}
	collabState.tokens[user+"\x00margin"] =
		collabCacheEntry{token: "old", expiresAt: time.Now().Add(10 * time.Second)}
	collabState.tokens[user+"\x00usable"] =
		collabCacheEntry{token: "kept", expiresAt: time.Now().Add(time.Minute)}
	collabState.mu.Unlock()

	_, err := Get(WithApp(context.Background(), App{Key: "one"}), user)
	require.NoError(t, err)

	collabState.mu.Lock()
	defer collabState.mu.Unlock()
	mine := 0
	for key := range collabState.tokens {
		if strings.HasPrefix(key, user+"\x00") {
			mine++
		}
	}
	assert.Equal(t, 2, mine, "the usable token and the new one")
	assert.Contains(t, collabState.tokens, user+"\x00usable")
}
