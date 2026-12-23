package socket

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	sio "github.com/zishang520/socket.io-client-go/socket"

	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

// The one reconnect after a dropped socket passes on the advice to wait.
func TestRateLimit_OnReconnectTellsTheAgentToWait(t *testing.T) {
	wasDial, wasSend := dial, send
	t.Cleanup(func() { dial, send = wasDial, wasSend })
	dials := 0
	dial = func(context.Context, string, string, string) (*sio.Socket, error) {
		dials++
		if dials == 1 {
			return &sio.Socket{}, nil // not connected: the emit's failure reads as a drop
		}
		return nil, &mcperr.McpError{Code: mcperr.ConnectionError, Message: "Retry in 9 seconds.", Wait: true}
	}
	send = func(*sio.Socket, string, any, time.Duration) (AckResult, error) {
		return nil, errors.New("socket has been disconnected")
	}

	_, err := SocketEmitWithAckNS(context.Background(), NamespaceCanvas, "dropped", "reconnecting", "write", nil)

	assert.ErrorContains(t, err, "Retry in 9 seconds")
	assert.Equal(t, 2, dials)
}
