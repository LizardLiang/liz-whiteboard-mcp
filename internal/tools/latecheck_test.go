package tools

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	sdkauth "github.com/modelcontextprotocol/go-sdk/auth"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/auth"
)

// The token is checked when the headers arrive; the body of a request may be
// completed much later. A tool must not run for a token that ended in between,
// for one call or for several in one request.
func TestTokenEndedWhileTheRequestWasOpenRunsNoTool(t *testing.T) {
	server := NewServer(&mcp.Implementation{Name: "t", Version: "1"}, ToolsetSet{})
	var ran atomic.Int32
	mcp.AddTool(server, &mcp.Tool{Name: "probe"},
		func(context.Context, *mcp.CallToolRequest, struct{}) (*mcp.CallToolResult, any, error) {
			ran.Add(1)
			return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: "secret"}}}, nil, nil
		})

	var ended atomic.Bool
	verified := make(chan struct{}, 16)
	verify := auth.RequireCurrentTokenVersion(
		func(context.Context, string, *http.Request) (*sdkauth.TokenInfo, error) {
			return &sdkauth.TokenInfo{
				UserID:     "owner",
				Expiration: time.Now().Add(time.Hour),
				Extra:      map[string]any{auth.TokenVersionKey: int64(0)},
			}, nil
		},
		func(context.Context, string, auth.Stamp) (bool, error) {
			current := !ended.Load()
			verified <- struct{}{}
			return current, nil
		})
	handler := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return server }, nil)
	ts := httptest.NewServer(sdkauth.RequireBearerToken(verify, nil)(handler))
	defer ts.Close()

	session := ""
	post := func(body io.Reader) *http.Response {
		req, err := http.NewRequest(http.MethodPost, ts.URL, body)
		require.NoError(t, err)
		req.Header.Set("Authorization", "Bearer x")
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json, text/event-stream")
		req.Header.Set("Mcp-Protocol-Version", "2025-03-26")
		if session != "" {
			req.Header.Set("Mcp-Session-Id", session)
		}
		res, err := http.DefaultClient.Do(req)
		require.NoError(t, err)
		return res
	}
	read := func(res *http.Response) string {
		defer res.Body.Close()
		text, err := io.ReadAll(res.Body)
		require.NoError(t, err)
		return string(text)
	}

	res := post(strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}`))
	session = res.Header.Get("Mcp-Session-Id")
	read(res)
	read(post(strings.NewReader(`{"jsonrpc":"2.0","method":"notifications/initialized"}`)))

	call := func(id string) string {
		return `{"jsonrpc":"2.0","id":` + id + `,"method":"tools/call","params":{"name":"probe","arguments":{}}}`
	}
	for name, body := range map[string]string{
		"one call":             call("2"),
		"three in one request": "[" + call("3") + "," + call("4") + "," + call("5") + "]",
	} {
		ended.Store(false)
		ran.Store(0)
		for len(verified) > 0 {
			<-verified
		}
		reader, writer := io.Pipe()
		done := make(chan string, 1)
		go func() {
			res := post(reader)
			done <- read(res)
		}()
		_, err := writer.Write([]byte(body[:1]))
		require.NoError(t, err)
		<-verified // the headers are in and the token has passed
		ended.Store(true)
		_, err = writer.Write([]byte(body[1:]))
		require.NoError(t, err)
		writer.Close()

		answer := <-done
		assert.Zero(t, ran.Load(), name)
		assert.NotContains(t, answer, "secret", name)
		assert.Contains(t, answer, "ended by a password reset or a revoke", name)
	}
}
