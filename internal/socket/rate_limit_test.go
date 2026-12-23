package socket

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestRateLimit_CredentialRefusalOnASocketTellsTheAgentToWait(t *testing.T) {
	tokens := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer tokens.Close()
	t.Setenv("COLLAB_TOKEN_URL", tokens.URL)

	_, err := GetConnection(context.Background(), NamespaceCanvas, "board", "limited")

	assert.ErrorContains(t, err, "Retry in 60 seconds")
}

func TestRateLimit_RefusedAckTellsTheAgentToWait(t *testing.T) {
	ack := AckResult{"ok": false, "code": "RATE_LIMITED", "message": "Too many requests, slow down"}

	assert.Equal(t, "Too many requests, slow down. Wait a few seconds and retry.", ack.Message())
	assert.Equal(t, "Gone", AckResult{"code": "NOT_FOUND", "message": "Gone"}.Message())
}