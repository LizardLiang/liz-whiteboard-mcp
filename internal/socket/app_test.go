package socket

import (
	"context"
	"testing"

	"github.com/stretchr/testify/assert"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/collabtoken"
)

// A pooled socket authenticated for one app serves no other app of the same
// user, and none after the app was revoked and connected again.
func TestPoolKey_AppsDoNotShareASocket(t *testing.T) {
	of := func(app collabtoken.App) socketKey {
		ctx := collabtoken.WithApp(context.Background(), app)
		return poolKey(ctx, NamespaceWhiteboard, "wb", "owner")
	}
	one := of(collabtoken.App{Key: "one"})
	for _, other := range []socketKey{
		of(collabtoken.App{Key: "two"}),
		of(collabtoken.App{Key: "one", Version: 1}),
		of(collabtoken.App{IssuedAt: 100}),
	} {
		assert.NotEqual(t, one, other)
		assert.NotEqual(t, one.dialKey(), other.dialKey())
	}
	assert.Equal(t, one, of(collabtoken.App{Key: "one", IssuedAt: 100}))
}
