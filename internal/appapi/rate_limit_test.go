package appapi

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
)

// A 429 from the app tells the agent to wait, whichever call met it.
func TestRateLimit_CredentialRefusalTellsTheAgentToWait(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Retry-After", "17")
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer srv.Close()
	t.Setenv("COLLAB_TOKEN_URL", srv.URL)
	ctx := context.Background()

	calls := map[string]func() error{
		"lifecycle": func() error { _, err := CreateProject(ctx, "limited", CreateProjectRequest{Name: "n"}); return err },
		"canvas board": func() error { _, err := DeleteCanvasBoard(ctx, "limited", "b"); return err },
		"image upload": func() error { _, err := UploadCanvasAsset(ctx, "limited", "b", []byte("x"), "f"); return err },
		"issue board": func() error { _, err := IssueBoardCall(ctx, "limited", map[string]any{}); return err },
		"render token": func() error { _, err := MintRenderToken(ctx, "limited", "canvas", "b", "none"); return err },
		"table reference": func() error { _, err := ListTableReferences(ctx, "limited", "w"); return err },
	}
	for name, call := range calls {
		t.Run(name, func(t *testing.T) {
			assert.ErrorContains(t, call(), "Retry in 17 seconds")
		})
	}
}

func TestRateLimit_CanvasBoardRouteTellsTheAgentToWait(t *testing.T) {
	err := statusError(http.StatusTooManyRequests, "http://app", "none")
	assert.ErrorContains(t, err, "Wait 60 seconds and retry")
}
