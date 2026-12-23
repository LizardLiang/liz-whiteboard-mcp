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

// The AS is told which version of access token is acting, and a token cached for
// one version is never handed to a request of another.
func TestGet_TokenVersionIsSentAndCachedPerVersion(t *testing.T) {
	resetCollabCache()
	var bodies []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		require.NoError(t, json.NewDecoder(r.Body).Decode(&body))
		bodies = append(bodies, body)
		json.NewEncoder(w).Encode(collabTokenResponse{Token: fmt.Sprintf("jwt-%d", len(bodies)), ExpiresIn: 120})
	}))
	defer srv.Close()
	t.Setenv("COLLAB_TOKEN_URL", srv.URL)
	collabState.client = srv.Client()

	v0 := WithTokenVersion(context.Background(), 0)
	v1 := WithTokenVersion(context.Background(), 1)
	for _, step := range []struct {
		ctx  context.Context
		want string
	}{{v0, "jwt-1"}, {v0, "jwt-1"}, {v1, "jwt-2"}, {v1, "jwt-2"}, {context.Background(), "jwt-3"}} {
		got, err := Get(step.ctx, "owner")
		require.NoError(t, err)
		assert.Equal(t, step.want, got)
	}
	assert.Equal(t, float64(0), bodies[0]["token_version"])
	assert.Equal(t, float64(1), bodies[1]["token_version"])
	assert.NotContains(t, bodies[2], "token_version")

	Flush("owner")
	got, err := Get(v1, "owner")
	require.NoError(t, err)
	assert.Equal(t, "jwt-4", got)
}
