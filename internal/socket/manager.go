// Package socket implements a lazy per-(namespace,resource,user) Socket.IO
// client connection pool. It handles FR-021/FR-022: mid-session token expiry
// with one reconnect attempt, and emit-with-ack with a 5-second timeout.
//
// Phase 4 change (Phase 4 confused-deputy fix):
//   - Pool key changed from whiteboardID alone to (whiteboardID, userID) so each
//     user gets their own socket and connections are never shared across users.
//   - Authentication changed from LIZ_SESSION_TOKEN cookie to a short-lived
//     collab-audience JWT obtained from the AS via /api/collab-token. The JWT is
//     passed via socket.io's SetAuth({token: jwt}), read server-side as
//     socket.handshake.auth.token.
//   - SocketEmitWithAck now accepts a userID parameter which is threaded to
//     GetConnection and used for JWT acquisition.
//
// Canvas change (canvas-whiteboard-mcp-support, Wave 0):
//   - The collaboration server serves two namespaces: /whiteboard/:whiteboardId
//     for the ER diagram and /canvas/:boardId for the canvas engine. The
//     namespace is therefore an explicit parameter of every connection, not a
//     hardcoded path segment.
//   - Pool key extended to (namespace, resourceID, userID). Canvas board ids and
//     whiteboard ids are both randomUUID() values drawn from one id space, so
//     without the namespace component the two id spaces alias in one map.
//   - The handshake is unchanged: the same collab-audience JWT authenticates
//     both namespaces, and both signal readiness with the application-level
//     "connected" event, so waitForConnect applies as-is.
//
// Ported from src/mcp/socket-manager.ts using
// github.com/zishang520/socket.io-client-go.
package socket

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	clienttransports "github.com/zishang520/engine.io-client-go/transports"
	eiotypes "github.com/zishang520/engine.io/v2/types"
	sio "github.com/zishang520/socket.io-client-go/socket"
	"golang.org/x/sync/singleflight"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/collabtoken"
	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

const ackTimeout = 5 * time.Second

// connectTimeout bounds how long we wait for the Socket.IO namespace handshake
// (including the server's auth middleware). Defaults to 5s but can be raised via
// LIZ_SOCKET_CONNECT_TIMEOUT_MS for servers whose auth middleware hits a
// high-latency / cold database on first connect.
func connectTimeout() time.Duration {
	if v := os.Getenv("LIZ_SOCKET_CONNECT_TIMEOUT_MS"); v != "" {
		if ms, err := strconv.Atoi(v); err == nil && ms > 0 {
			return time.Duration(ms) * time.Millisecond
		}
	}
	return 5 * time.Second
}

// AckResult is the decoded ack object returned by the collaboration server.
type AckResult map[string]any

// OK reports whether the ack indicated success. A missing "ok" field is treated
// as success (matches the TS `ack.ok === false` check).
func (a AckResult) OK() bool {
	v, ok := a["ok"]
	if !ok {
		return true
	}
	b, _ := v.(bool)
	return b
}

// Code returns the ack's error code string, if present.
func (a AckResult) Code() string {
	s, _ := a["code"].(string)
	return s
}

// Message returns the ack's error message string, if present.
func (a AckResult) Message() string {
	s, _ := a["message"].(string)
	if a.Code() == "RATE_LIMITED" {
		s = strings.TrimSuffix(s, ".") + ". Wait a few seconds and retry."
	}
	return s
}

// Entity returns the ack's entity payload, if present.
func (a AckResult) Entity() any {
	return a["entity"]
}

// Socket.IO namespace families served by the collaboration server. The
// namespace path is <baseURL>/<namespace>/<resourceID>.
const (
	// NamespaceWhiteboard carries the ER diagram events (table:*, column:*,
	// relationship:*, area:*) for one Whiteboard id.
	NamespaceWhiteboard = "whiteboard"
	// NamespaceCanvas carries the canvas engine events (element:*) for one
	// CanvasBoard id.
	NamespaceCanvas = "canvas"
)

// socketKey is the pool key: (namespace, resourceID, userID).
//   - namespace keeps whiteboard ids and canvas board ids apart. Both are
//     randomUUID() values from one id space, so a key without the namespace
//     would let a canvas board and a whiteboard share one pooled socket.
//   - userID ensures that users never share a socket connection, which would
//     confuse the collab server's per-socket identity model.
type socketKey struct {
	namespace  string
	resourceID string
	userID     string
	// version is the access token version the socket was dialled for, so no
	// request uses a socket opened before a password reset for one after it.
	version int64
	// app is collabtoken.AppScope: a socket serves only the app it was dialled
	// for, so revoking one app leaves no other app on its socket.
	app string
}

// dialKey is the singleflight key for this pool key. It must discriminate
// exactly as much as the map key, or two dials on different namespaces would be
// coalesced into one socket.
func (k socketKey) dialKey() string {
	key := k.namespace + ":" + k.resourceID + ":" + k.userID
	if k.version != 0 {
		key += ":" + strconv.FormatInt(k.version, 10)
	}
	if k.app != "" {
		key += ":" + k.app
	}
	return key
}

// poolKey is the key of the socket this request may use.
func poolKey(ctx context.Context, namespace, resourceID, userID string) socketKey {
	version, _ := collabtoken.TokenVersion(ctx)
	return socketKey{namespace: namespace, resourceID: resourceID, userID: userID,
		version: version, app: collabtoken.AppScope(ctx)}
}

// Events of the collaboration protocol, written once. The server defines
// them in src/lib/socket-protocol.ts (SERVER_ERROR_EVENT, SESSION_EXPIRED_EVENT).
const (
	eventConnected      = "connected"
	eventConnectError   = "connect_error"
	eventSessionExpired = "session_expired"
	eventServerError    = "server_error"
)

var (
	connections = make(map[socketKey]*sio.Socket)
	mu          sync.Mutex
	dialGroup   singleflight.Group

	// socketOpen reports whether a pooled socket can still be used; a test
	// replaces it, as it cannot open a live connection.
	socketOpen = func(s *sio.Socket) bool { return s.Connected() }

	// disconnectSocket closes one pooled socket; a test replaces it to record
	// which socket was closed without a live connection.
	disconnectSocket = func(s *sio.Socket) { s.Disconnect() }
)

func connectionError() error {
	return mcperr.New(mcperr.ConnectionError, mcperr.MsgConnectionError)
}

// socketBaseURL returns the collaboration server origin, LIZ_SOCKET_URL or the
// local development default.
func socketBaseURL() string {
	if v := os.Getenv("LIZ_SOCKET_URL"); v != "" {
		return v
	}
	return "ws://localhost:3010"
}

// socketURI builds the namespace URI for one resource. A trailing slash on the
// base URL is trimmed: "//canvas/<id>" would be a different namespace to the
// server.
func socketURI(baseURL, namespace, resourceID string) string {
	return fmt.Sprintf("%s/%s/%s", strings.TrimSuffix(baseURL, "/"), namespace, resourceID)
}

// createSocket builds a fresh Socket.IO client for one namespace and resource,
// authenticated as the given user via a collab-audience JWT.
func createSocket(ctx context.Context, namespace, resourceID, userID string) (*sio.Socket, error) {
	uri := socketURI(socketBaseURL(), namespace, resourceID)

	// Obtain a collab-audience JWT for this user from the AS.
	// The JWT has aud=COLLAB_RESOURCE_URI, sub=userID, exp=now+120s.
	// The collab server validates it via the AS public key.
	collabJWT, err := collabtoken.Get(ctx, userID)
	if err != nil {
		return nil, fmt.Errorf("get collab token for user %s: %w", userID, err)
	}

	opts := sio.DefaultOptions()
	opts.SetTransports(eiotypes.NewSet(clienttransports.Polling, clienttransports.WebSocket))
	// Pass JWT via socket.io auth (CONNECT packet), not HTTP headers.
	// The collab server reads socket.handshake.auth.token.
	opts.SetAuth(map[string]any{"token": collabJWT})
	// Remove Cookie header — LIZ_SESSION_TOKEN is no longer used.
	opts.SetExtraHeaders(http.Header{})
	opts.SetReconnection(false) // we manage reconnect explicitly (FR-021)

	return sio.Connect(uri, opts)
}

// waitForConnect blocks until the socket connects or the timeout elapses.
func waitForConnect(sock *sio.Socket, timeout time.Duration) error {
	connected := make(chan struct{}, 1)
	failed := make(chan struct{}, 1)

	// The server registers its write-event handlers (table:create, etc.) only
	// AFTER two awaited DB calls inside its async `connection` handler, and
	// signals readiness with an application-level "connected" event. Waiting for
	// the low-level "connect" alone races that registration and silently drops
	// the first emit, so we gate readiness on the "connected" app event.
	sock.Once(eventConnected, func(...any) {
		select {
		case connected <- struct{}{}:
		default:
		}
	})
	sock.Once(eventConnectError, func(...any) {
		select {
		case failed <- struct{}{}:
		default:
		}
	})

	select {
	case <-connected:
		return nil
	case <-failed:
		return connectionError()
	case <-time.After(timeout):
		return connectionError()
	}
}

// dropClosedLocked forgets the sockets the server closed. A revoke or a reset
// closes them and the next request has a new key, so nothing else would remove
// them. The caller holds mu.
func dropClosedLocked() {
	for key, sock := range connections {
		if !socketOpen(sock) {
			disconnectSocket(sock)
			delete(connections, key)
		}
	}
}

// removeIfSame disconnects and removes the pooled socket under key, but only
// when it is still `sock`. A late event from an old socket (its `server_error`
// handled after GetConnection dialled a replacement under the same key) must not
// drop the new one. The key keeps it scoped to one namespace: evicting a canvas
// socket leaves the whiteboard socket for the same id and user pooled.
func removeIfSame(key socketKey, sock *sio.Socket) {
	mu.Lock()
	defer mu.Unlock()
	if cur, ok := connections[key]; ok && cur == sock {
		if cur != nil {
			disconnectSocket(cur)
		}
		delete(connections, key)
	}
}

// dropOnServerError evicts the pooled socket the server cut with `server_error`.
func dropOnServerError(key socketKey, sock *sio.Socket) {
	fmt.Fprintf(os.Stderr,
		"[liz-whiteboard MCP] Server could not verify the session on %s %s (user %s). "+
			"Will reconnect on next write.\n", key.namespace, key.resourceID, key.userID)
	removeIfSame(key, sock)
}

// GetConnection returns (or lazily creates) the Socket.IO connection for
// (namespace, resourceID, userID). On a stale-but-cached socket it reconnects.
// On connect failure it returns CONNECTION_ERROR.
//
// namespace must be NamespaceWhiteboard or NamespaceCanvas; resourceID is the
// Whiteboard id or the CanvasBoard id respectively.
//
// W2: concurrent callers for the same (namespace, resource, user, token version, app)
// are coalesced via singleflight so that only one dial happens and no socket leaks.
func GetConnection(ctx context.Context, namespace, resourceID, userID string) (*sio.Socket, error) {
	key := poolKey(ctx, namespace, resourceID, userID)
	sfKey := key.dialKey()

	mu.Lock()
	existing, ok := connections[key]
	if ok && existing.Connected() {
		mu.Unlock()
		return existing, nil
	}
	if ok {
		existing.Disconnect()
		delete(connections, key)
	}
	mu.Unlock()

	v, err, _ := dialGroup.Do(sfKey, func() (any, error) {
		// Re-check under singleflight: a parallel goroutine may have just stored
		// a fresh connection while we waited to enter.
		mu.Lock()
		if ex, ok := connections[key]; ok && ex.Connected() {
			mu.Unlock()
			return ex, nil
		}
		mu.Unlock()

		sock, err := createSocket(ctx, namespace, resourceID, userID)
		if advice, limited := collabtoken.WaitAdvice(err); limited {
			return nil, &mcperr.McpError{Code: mcperr.ConnectionError, Message: advice, Wait: true}
		}
		if err != nil {
			return nil, connectionError()
		}
		if err := waitForConnect(sock, connectTimeout()); err != nil {
			sock.Disconnect()
			return nil, err
		}

		// FR-021: when the server signals session expiry, clean up for reconnect.
		sock.On(eventSessionExpired, func(...any) {
			fmt.Fprintf(os.Stderr,
				"[liz-whiteboard MCP] Session expired on %s %s (user %s). "+
					"Will attempt one reconnect on next write.\n", namespace, resourceID, userID)
			// Flush the cached collab JWT so the next reconnect fetches a fresh one.
			collabtoken.Flush(userID)
			removeIfSame(key, sock)
		})

		// The server could not check the session (its database was unreachable): the
		// session is still valid, so keep the cached collab JWT and only drop the
		// pooled socket. The next call opens a fresh one.
		sock.On(eventServerError, func(...any) {
			dropOnServerError(key, sock)
		})

		mu.Lock()
		dropClosedLocked()
		connections[key] = sock
		mu.Unlock()
		return sock, nil
	})
	if err != nil {
		return nil, err
	}
	return v.(*sio.Socket), nil
}

// dial and send are what SocketEmitWithAckNS goes through; tests replace them.
var (
	dial = GetConnection
	send = emitAck
)

// ackOutcome carries the result of a single emit-with-ack callback.
type ackOutcome struct {
	args []any
	err  error
}

// emitAck performs a single emit-with-ack with timeout, blocking for the result.
func emitAck(sock *sio.Socket, event string, payload any, timeout time.Duration) (AckResult, error) {
	resultCh := make(chan ackOutcome, 1)
	sock.Timeout(timeout).EmitWithAck(event, payload)(func(args []any, err error) {
		resultCh <- ackOutcome{args: args, err: err}
	})
	out := <-resultCh
	if out.err != nil {
		return nil, out.err
	}
	if len(out.args) == 0 {
		return AckResult{}, nil
	}
	if m, ok := out.args[0].(map[string]any); ok {
		return AckResult(m), nil
	}
	// Non-object ack: wrap so callers can still inspect.
	return AckResult{"ok": true, "entity": out.args[0]}, nil
}

// ackErrorIsTimeout returns true when an emit-with-ack error should be treated
// as a connection timeout (FR-022 → CONNECTION_ERROR) rather than a disconnect
// (FR-021 → reconnect attempt).
//
// W7: instead of matching the library's error string ("timeout"/"operation"),
// we use the socket's connection state as the authoritative signal:
//   - sock still connected → the error was a 5s ack timeout → CONNECTION_ERROR
//   - sock disconnected    → network/session drop → try one reconnect (FR-021)
//
// Exposed as a package-level function so manager_test.go can unit-test it
// without a live Socket.IO server.
func ackErrorIsTimeout(_ error, connected bool) bool {
	return connected
}

// SocketEmitWithAck emits an ER diagram event on /whiteboard/<whiteboardID>.
// It is the whiteboard-namespace wrapper over SocketEmitWithAckNS and keeps the
// signature every existing ER tool already calls.
func SocketEmitWithAck(ctx context.Context, whiteboardID, userID, event string, payload any) (AckResult, error) {
	return SocketEmitWithAckNS(ctx, NamespaceWhiteboard, whiteboardID, userID, event, payload)
}

// SocketEmitWithAckNS emits a Socket.IO event on <namespace>/<resourceID> and
// awaits an ack (FR-022). On timeout it returns CONNECTION_ERROR. On disconnect
// (session_expired or network drop) it attempts ONE reconnect and re-sends the
// same payload (FR-021); if the reconnect fails it returns SESSION_EXPIRED.
//
// The re-send is harmless: every create carries a client-generated id, so a
// re-sent create that already landed is refused (ALREADY_EXISTS) instead of
// making a second row, an update re-sent sets the same state, and a delete
// re-sent after it landed gets NOT_FOUND. After an error or a refusal the
// caller resolves the outcome by reading the row back
// (internal/tools/idempotent.go: resolveDeleteNotFound for that NOT_FOUND);
// this function does not.
//
// namespace must be NamespaceWhiteboard or NamespaceCanvas.
//
// userID must be the authenticated User.id from the request context (auth.UserID(ctx)).
// It is used to: (a) scope the connection to this user, (b) obtain a per-user
// collab-audience JWT from the AS.
func SocketEmitWithAckNS(ctx context.Context, namespace, resourceID, userID, event string, payload any) (AckResult, error) {
	sock, err := dial(ctx, namespace, resourceID, userID)
	if err != nil {
		return nil, err
	}

	ack, err := send(sock, event, payload, ackTimeout)
	if err == nil {
		return ack, nil
	}

	// W7: use connection state to classify the error, not string matching.
	if ackErrorIsTimeout(err, sock.Connected()) {
		// Socket still alive → ack timed out → CONNECTION_ERROR (FR-022).
		return nil, connectionError()
	}

	// Socket disconnected → attempt ONE reconnect (FR-021).
	removeIfSame(poolKey(ctx, namespace, resourceID, userID), sock)
	fmt.Fprintf(os.Stderr,
		"[liz-whiteboard MCP] Socket disconnected on %s emit (user %s). "+
			"Attempting one reconnect (FR-021)...\n", event, userID)
	sock, rerr := dial(ctx, namespace, resourceID, userID)
	if rerr != nil {
		var refused *mcperr.McpError
		if errors.As(rerr, &refused) && refused.Wait {
			return nil, refused
		}
		return nil, mcperr.New(mcperr.SessionExpired, mcperr.MsgSessionExpired)
	}
	ack, rerr = send(sock, event, payload, ackTimeout)
	if rerr != nil {
		return nil, mcperr.New(mcperr.SessionExpired, mcperr.MsgSessionExpired)
	}
	return ack, nil
}

// CloseAll disconnects all pooled sockets. Registered on process exit/signals.
func CloseAll() {
	mu.Lock()
	defer mu.Unlock()
	for key, sock := range connections {
		if sock != nil {
			sock.Disconnect()
		}
		delete(connections, key)
	}
}
