package socket

import (
	"testing"

	"github.com/stretchr/testify/assert"
	sio "github.com/zishang520/socket.io-client-go/socket"
)

// A revoke closes the app's sockets and its next request has a new key, so a
// closed socket must leave the pool.
func TestDropClosedForgetsOnlyTheClosedSockets(t *testing.T) {
	open, closed := &sio.Socket{}, &sio.Socket{}
	var disconnected []*sio.Socket
	wasOpen, wasDisconnect := socketOpen, disconnectSocket
	socketOpen = func(s *sio.Socket) bool { return s != closed }
	disconnectSocket = func(s *sio.Socket) { disconnected = append(disconnected, s) }
	kept := socketKey{namespace: NamespaceCanvas, resourceID: "board", userID: "u", app: "one\x001"}
	gone := socketKey{namespace: NamespaceCanvas, resourceID: "board", userID: "u", app: "one\x000"}

	mu.Lock()
	defer func() {
		delete(connections, kept)
		delete(connections, gone)
		mu.Unlock()
		socketOpen, disconnectSocket = wasOpen, wasDisconnect
	}()
	connections[kept] = open
	connections[gone] = closed

	dropClosedLocked()

	assert.Same(t, open, connections[kept])
	assert.NotContains(t, connections, gone)
	assert.Equal(t, []*sio.Socket{closed}, disconnected)
}
