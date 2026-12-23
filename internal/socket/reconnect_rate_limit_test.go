package socket

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"

	"github.com/stretchr/testify/assert"
	server "github.com/zishang520/socket.io/v2/socket"
)

// The one reconnect after a dropped socket meets the rate limit too.
func TestRateLimit_OnReconnectTellsTheAgentToWait(t *testing.T) {
	var minted atomic.Int32
	tokens := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if minted.Add(1) > 1 {
			w.Header().Set("Retry-After", "9")
			w.WriteHeader(http.StatusTooManyRequests)
			return
		}
		_, _ = io.WriteString(w, `{"token":"t","expires_in":120}`)
	}))
	defer tokens.Close()

	io1 := server.NewServer(nil, nil)
	assert.NoError(t, io1.Of("/"+NamespaceCanvas+"/dropped", nil).On("connection", func(args ...any) {
		client := args[0].(*server.Socket)
		_ = client.On("write", func(...any) {
			_ = client.Emit(eventSessionExpired)
			client.Disconnect(true)
		})
		_ = client.Emit(eventConnected)
	}))
	collab := httptest.NewServer(io1.ServeHandler(nil))
	defer collab.Close()
	defer io1.Close(nil)

	t.Setenv("COLLAB_TOKEN_URL", tokens.URL)
	t.Setenv("LIZ_SOCKET_URL", collab.URL)

	_, err := SocketEmitWithAckNS(context.Background(), NamespaceCanvas, "dropped", "reconnecting", "write", map[string]any{})

	assert.ErrorContains(t, err, "Retry in 9 seconds")
}
