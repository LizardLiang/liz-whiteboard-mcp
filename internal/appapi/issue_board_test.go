package appapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

func serveIssueBoardAPI(t *testing.T, h http.HandlerFunc) {
	t.Helper()
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	t.Setenv("LIZ_ISSUE_BOARD_API_URL", srv.URL)
	prev := client
	client = srv.Client()
	t.Cleanup(func() { client = prev })
}

func TestIssueBoardCall_PostsTheBodyWithTheCollabBearer(t *testing.T) {
	var gotMethod, gotAuth, gotType string
	var gotBody map[string]any
	serveIssueBoardAPI(t, func(w http.ResponseWriter, r *http.Request) {
		gotMethod = r.Method
		gotAuth = r.Header.Get("Authorization")
		gotType = r.Header.Get("Content-Type")
		require.NoError(t, json.NewDecoder(r.Body).Decode(&gotBody))
		_ = json.NewEncoder(w).Encode(map[string]any{"issue": map[string]any{"ref": "SIP-01 (u)"}})
	})

	out, err := issueBoardCall(context.Background(), "collab-jwt", map[string]any{"op": "issue_get", "code": "SIP-01"})
	require.NoError(t, err)

	assert.Equal(t, http.MethodPost, gotMethod)
	assert.Equal(t, "Bearer collab-jwt", gotAuth)
	assert.Equal(t, "application/json", gotType)
	assert.Equal(t, "issue_get", gotBody["op"])
	assert.Equal(t, "SIP-01 (u)", out["issue"].(map[string]any)["ref"])
}

func TestIssueBoardCall_MapsStatusesOntoTheErrorTaxonomy(t *testing.T) {
	cases := []struct {
		status int
		body   string
		code   mcperr.Code
		text   string
	}{
		{400, `{"message":"No state \"x\" on this board."}`, mcperr.ValidationError, `No state "x"`},
		{401, `{"message":"leak: Bearer abc"}`, mcperr.SessionExpired, "rejected"},
		{403, `{"message":"leak"}`, mcperr.Forbidden, "EDITOR"},
		{404, `{"message":"Issue SIP-09 not found."}`, mcperr.NotFound, "SIP-09"},
		{409, `{"message":"Issue was changed by someone else"}`, mcperr.ValidationError, "changed by someone else"},
		{429, `{}`, mcperr.ConnectionError, "rate limiting"},
		{500, `{"message":"SELECT * FROM Issue"}`, mcperr.ConnectionError, "HTTP 500"},
	}
	for _, c := range cases {
		serveIssueBoardAPI(t, func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(c.status)
			_, _ = w.Write([]byte(c.body))
		})
		_, err := issueBoardCall(context.Background(), "t", map[string]any{"op": "issue_get"})
		var me *mcperr.McpError
		require.ErrorAs(t, err, &me, "status %d", c.status)
		assert.Equal(t, c.code, me.Code, "status %d", c.status)
		assert.Contains(t, me.Message, c.text, "status %d", c.status)
		assert.NotContains(t, me.Message, "leak", "status %d", c.status)
		assert.NotContains(t, me.Message, "SELECT", "status %d", c.status)
	}
}

func TestIssueBoardCall_UnreachableAppIsAConnectionError(t *testing.T) {
	t.Setenv("LIZ_ISSUE_BOARD_API_URL", "http://127.0.0.1:1")
	_, err := issueBoardCall(context.Background(), "t", map[string]any{"op": "issue_get"})
	var me *mcperr.McpError
	require.ErrorAs(t, err, &me)
	assert.Equal(t, mcperr.ConnectionError, me.Code)
}
