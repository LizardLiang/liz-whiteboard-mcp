package collabtoken

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// A collaboration token made for one app serves no other: it would outlive a
// revoke of the first, and end with it for the second.
func TestGet_AppIsSentAndCachedPerApp(t *testing.T) {
	var bodies []map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		require.NoError(t, json.NewDecoder(r.Body).Decode(&body))
		bodies = append(bodies, body)
		json.NewEncoder(w).Encode(collabTokenResponse{Token: fmt.Sprintf("jwt-%d", len(bodies)), ExpiresIn: 120})
	}))
	defer server.Close()
	t.Setenv("COLLAB_TOKEN_URL", server.URL)
	user := t.Name()
	defer Flush(user)

	of := func(app App) string {
		token, err := Get(WithApp(WithTokenVersion(context.Background(), 0), app), user)
		require.NoError(t, err)
		return token
	}
	one := of(App{Key: "one", Version: 0, IssuedAt: 100})
	assert.Equal(t, one, of(App{Key: "one", Version: 0, IssuedAt: 200}), "one app shares its token")
	assert.NotEqual(t, one, of(App{Key: "two", Version: 0}))
	assert.NotEqual(t, one, of(App{Key: "one", Version: 1}), "connected again")
	unnamed := of(App{IssuedAt: 100})
	assert.NotEqual(t, unnamed, of(App{IssuedAt: 200}))

	require.Len(t, bodies, 5)
	assert.Equal(t, "one", bodies[0]["app_key"])
	assert.Equal(t, float64(0), bodies[0]["app_version"])
	assert.NotContains(t, bodies[0], "token_iat")
	assert.Equal(t, float64(100), bodies[3]["token_iat"])
	assert.NotContains(t, bodies[3], "app_key")

	Flush(user)
	assert.NotEqual(t, one, of(App{Key: "one", Version: 0}), "Flush drops every app of the user")
}
