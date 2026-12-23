package tools

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strconv"
	"testing"
	"time"

	sdkauth "github.com/modelcontextprotocol/go-sdk/auth"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/auth"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/collabtoken"
)

type bearerTransport struct{ token *string }

func (b bearerTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	r.Header.Set("Authorization", "Bearer "+*b.token)
	return http.DefaultTransport.RoundTrip(r)
}

// A session keeps the context of the request that started it, so the version
// must come from the token of the request being handled.
func TestTokenVersionOfTheCurrentRequestReachesTheTool(t *testing.T) {
	// The server as it is built for real, so a middleware left out of it fails.
	server := NewServer(&mcp.Implementation{Name: "t", Version: "1"}, ToolsetSet{})
	var seen []string
	mcp.AddTool(server, &mcp.Tool{Name: "seen"},
		func(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, any, error) {
			if v, ok := collabtoken.TokenVersion(ctx); ok {
				seen = append(seen, strconv.FormatInt(v, 10)+" "+collabtoken.AppScope(ctx))
			} else {
				seen = append(seen, "none")
			}
			return &mcp.CallToolResult{}, nil, nil
		})

	verify := func(_ context.Context, token string, _ *http.Request) (*sdkauth.TokenInfo, error) {
		v, err := strconv.ParseInt(token, 10, 64)
		if err != nil {
			return nil, sdkauth.ErrInvalidToken
		}
		return &sdkauth.TokenInfo{
			UserID:     "owner",
			Expiration: time.Now().Add(time.Hour),
			Extra: map[string]any{
				auth.TokenVersionKey: v,
				auth.AppKeyKey:       "app-" + token,
				auth.AppVersionKey:   v,
			},
		}, nil
	}
	handler := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return server }, nil)
	ts := httptest.NewServer(sdkauth.RequireBearerToken(verify, nil)(handler))
	defer ts.Close()

	token := "0"
	client := mcp.NewClient(&mcp.Implementation{Name: "c", Version: "1"}, nil)
	session, err := client.Connect(context.Background(), &mcp.StreamableClientTransport{
		Endpoint:   ts.URL,
		HTTPClient: &http.Client{Transport: bearerTransport{&token}},
	}, nil)
	require.NoError(t, err)
	defer session.Close()

	call := func() {
		_, err := session.CallTool(context.Background(), &mcp.CallToolParams{Name: "seen"})
		require.NoError(t, err)
	}
	call()
	token = "1"
	call()

	// The app too: without it the app hands out tokens no revoke applies to.
	assert.Equal(t, []string{"0 app-0\x000", "1 app-1\x001"}, seen)
}
