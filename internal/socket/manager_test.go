package socket

import (
	"errors"
	"sync"
	"testing"

	sio "github.com/zishang520/socket.io-client-go/socket"

	"github.com/stretchr/testify/assert"
)

// TestAckErrorIsTimeout verifies the W7 classification logic:
//   - when the socket is still connected, any ack error is treated as a
//     5-second timeout → returns true (→ CONNECTION_ERROR in the caller)
//   - when the socket is disconnected, the error is a drop → returns false
//     (→ reconnect attempt in the caller)
//
// The classification is intentionally independent of the error message text,
// making it robust against changes to the upstream Socket.IO library's error
// string formatting.
func TestAckErrorIsTimeout_ConnectedSocket(t *testing.T) {
	// Socket still connected after ack error → must be a timeout (FR-022).
	err := errors.New("some library-specific timeout description")
	assert.True(t, ackErrorIsTimeout(err, true),
		"connected socket with ack error should classify as timeout→CONNECTION_ERROR")
}

func TestAckErrorIsTimeout_DisconnectedSocket(t *testing.T) {
	// Socket disconnected → session drop, not a timeout.
	err := errors.New("socket disconnected")
	assert.False(t, ackErrorIsTimeout(err, false),
		"disconnected socket should not classify as timeout; needs reconnect attempt")
}

func TestAckErrorIsTimeout_NilError_Connected(t *testing.T) {
	// Nil error with connected=true (degenerate case) → still classified as timeout.
	// In practice SocketEmitWithAck never calls this when err==nil, but the
	// function should be pure and consistent.
	assert.True(t, ackErrorIsTimeout(nil, true))
}

func TestAckErrorIsTimeout_NilError_Disconnected(t *testing.T) {
	assert.False(t, ackErrorIsTimeout(nil, false))
}

// TestAckErrorIsTimeout_OperationCancelled verifies that the old string-match
// heuristic ("operation") is NOT the classification criterion — the connection
// state is. Both connected and disconnected states with an "operation cancelled"
// error must be classified correctly by state alone.
func TestAckErrorIsTimeout_IgnoresErrorText(t *testing.T) {
	opErr := errors.New("operation cancelled")
	// Connected → timeout (true), regardless of message content.
	assert.True(t, ackErrorIsTimeout(opErr, true))
	// Disconnected → reconnect needed (false), regardless of message content.
	assert.False(t, ackErrorIsTimeout(opErr, false))
}

// TestDropOnServerError_RemovesOnlyThatConnection: a server_error cut evicts the
// pooled socket of that namespace/resource/user and leaves every other one.
func TestDropOnServerError_RemovesOnlyThatConnection(t *testing.T) {
	mine := socketKey{namespace: NamespaceWhiteboard, resourceID: "wb1", userID: "u1"}
	other := socketKey{namespace: NamespaceCanvas, resourceID: "wb1", userID: "u1"}
	mineSock, otherSock := &sio.Socket{}, &sio.Socket{}
	closed := withRecordedDisconnects(t)
	mu.Lock()
	connections[mine] = mineSock
	connections[other] = otherSock
	mu.Unlock()
	t.Cleanup(func() {
		mu.Lock()
		delete(connections, mine)
		delete(connections, other)
		mu.Unlock()
	})

	dropOnServerError(mine, mineSock)

	mu.Lock()
	defer mu.Unlock()
	_, mineLeft := connections[mine]
	_, otherLeft := connections[other]
	assert.False(t, mineLeft)
	assert.True(t, otherLeft)
	assert.Equal(t, []*sio.Socket{mineSock}, *closed)
}

// withRecordedDisconnects replaces the socket close with a recorder, so two
// distinct socket values can be pooled without a live connection (a zero-value
// Socket must never be closed for real).
func withRecordedDisconnects(t *testing.T) *[]*sio.Socket {
	t.Helper()
	var closed []*sio.Socket
	orig := disconnectSocket
	disconnectSocket = func(s *sio.Socket) { closed = append(closed, s) }
	t.Cleanup(func() { disconnectSocket = orig })
	return &closed
}

// TestRemoveIfSame_LateEventFromOldSocketKeepsTheNewOne (T-1): GetConnection
// replaced a disconnected socket under the same key; the old socket's late
// server_error must not drop and close the new one.
func TestRemoveIfSame_LateEventFromOldSocketKeepsTheNewOne(t *testing.T) {
	key := socketKey{namespace: NamespaceWhiteboard, resourceID: "wb-t1", userID: "u-t1"}
	oldSock, newSock := &sio.Socket{}, &sio.Socket{}
	closed := withRecordedDisconnects(t)
	mu.Lock()
	connections[key] = newSock
	mu.Unlock()
	t.Cleanup(func() {
		mu.Lock()
		delete(connections, key)
		mu.Unlock()
	})

	dropOnServerError(key, oldSock) // the old socket's late event

	mu.Lock()
	cur, ok := connections[key]
	mu.Unlock()
	assert.True(t, ok)
	assert.Same(t, newSock, cur, "the new socket stays pooled")
	assert.Empty(t, *closed, "the new socket is not closed")

	dropOnServerError(key, newSock) // the current socket's own event still evicts it
	mu.Lock()
	_, ok = connections[key]
	mu.Unlock()
	assert.False(t, ok)
	assert.Equal(t, []*sio.Socket{newSock}, *closed)
}

// TestRemoveIfSame_ConcurrentLateEvent runs the old socket's event against the
// replacement of the pooled socket; with -race it proves the pool is guarded.
func TestRemoveIfSame_ConcurrentLateEvent(t *testing.T) {
	key := socketKey{namespace: NamespaceCanvas, resourceID: "wb-t1r", userID: "u-t1r"}
	oldSock, newSock := &sio.Socket{}, &sio.Socket{}
	withRecordedDisconnects(t)
	mu.Lock()
	connections[key] = oldSock
	mu.Unlock()
	t.Cleanup(func() {
		mu.Lock()
		delete(connections, key)
		mu.Unlock()
	})

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		mu.Lock()
		connections[key] = newSock // GetConnection storing the replacement
		mu.Unlock()
	}()
	go func() {
		defer wg.Done()
		dropOnServerError(key, oldSock)
	}()
	wg.Wait()

	mu.Lock()
	defer mu.Unlock()
	cur, ok := connections[key]
	if ok {
		assert.Same(t, newSock, cur, "whatever the order, only the old socket may be dropped")
	}
}