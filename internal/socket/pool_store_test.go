package socket

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	sio "github.com/zishang520/socket.io-client-go/socket"
	server "github.com/zishang520/socket.io/v2/socket"
)

// Storing a new socket is what forgets the closed ones: a revoke or a reset
// gives the next request a new key, so nothing else would reach the old entry.
func TestGetConnection_StoringASocketForgetsTheClosedOnes(t *testing.T) {
	tokens := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, `{"token":"t","expires_in":120}`)
	}))
	defer tokens.Close()

	io1 := server.NewServer(nil, nil)
	require.NoError(t, io1.Of("/"+NamespaceCanvas+"/board", nil).On("connection", func(args ...any) {
		_ = args[0].(*server.Socket).Emit(eventConnected)
	}))
	collab := httptest.NewServer(io1.ServeHandler(nil))
	defer collab.Close()
	defer io1.Close(nil)

	t.Setenv("COLLAB_TOKEN_URL", tokens.URL)
	t.Setenv("LIZ_SOCKET_URL", collab.URL)

	stale := socketKey{namespace: NamespaceCanvas, resourceID: "board", userID: "gone", app: "one\x000"}
	mu.Lock()
	connections[stale] = &sio.Socket{}
	mu.Unlock()
	wasOpen, wasDisconnect := socketOpen, disconnectSocket
	socketOpen = func(s *sio.Socket) bool { return s != nil && s.Connected() }
	disconnectSocket = func(s *sio.Socket) {}
	t.Cleanup(func() { socketOpen, disconnectSocket = wasOpen, wasDisconnect })

	sock, err := GetConnection(context.Background(), NamespaceCanvas, "board", "new-user")
	require.NoError(t, err)
	defer sock.Disconnect()

	mu.Lock()
	defer mu.Unlock()
	defer delete(connections, poolKey(context.Background(), NamespaceCanvas, "board", "new-user"))
	assert.NotContains(t, connections, stale)
}
