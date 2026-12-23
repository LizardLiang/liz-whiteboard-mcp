package tools

import (
	"context"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/auth"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/collabtoken"
)

// bindTokenVersion is receiving middleware that puts the token version of the
// request being handled into the handler's context. That context otherwise
// comes from the request that started the session.
func bindTokenVersion(next mcp.MethodHandler) mcp.MethodHandler {
	return func(ctx context.Context, method string, req mcp.Request) (mcp.Result, error) {
		if extra := req.GetExtra(); extra != nil && extra.TokenInfo != nil {
			if version, ok := extra.TokenInfo.Extra[auth.TokenVersionKey].(int64); ok {
				ctx = collabtoken.WithTokenVersion(ctx, version)
			}
		}
		return next(ctx, method, req)
	}
}
