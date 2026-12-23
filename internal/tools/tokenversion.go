package tools

import (
	"context"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/auth"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/collabtoken"
)

// bindTokenVersion is receiving middleware for the token of the request being
// handled. It compares the token again, then puts its stamp into the handler's
// context; that context otherwise comes from the request that started the
// session.
//
// The second comparison is for a request that was open while its token ended:
// the token is checked when the headers arrive, and the handler runs when the
// body is complete. It runs for every message, each one of a batch included.
func bindTokenVersion(next mcp.MethodHandler) mcp.MethodHandler {
	return func(ctx context.Context, method string, req mcp.Request) (mcp.Result, error) {
		if extra := req.GetExtra(); extra != nil && extra.TokenInfo != nil {
			info := extra.TokenInfo.Extra
			if recheck, ok := info[auth.RecheckKey].(func(context.Context) error); ok {
				if err := recheck(ctx); err != nil {
					return nil, err
				}
			}
			if _, ok := info[auth.TokenVersionKey].(int64); ok {
				stamp := auth.StampOf(info)
				ctx = collabtoken.WithTokenVersion(ctx, stamp.TokenVersion)
				ctx = collabtoken.WithApp(ctx, collabtoken.App{
					Key:      stamp.AppKey,
					Version:  stamp.AppVersion,
					IssuedAt: stamp.IssuedAt,
				})
			}
		}
		return next(ctx, method, req)
	}
}
