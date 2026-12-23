// A password reset in the app ends every token issued before it.
//
// The app keeps a counter per user (User.tokenVersion), raises it in the reset
// transaction, and writes its value into the `token_version` claim of every
// token it signs. This server reads the same database, so it compares the two
// on every request. A token with no claim is version 0, the value every account
// has until its first reset.

package auth

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"math"
	"net/http"
	"os"

	sdkauth "github.com/modelcontextprotocol/go-sdk/auth"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/db"
)

// TokenVersionKey is the claim, and the TokenInfo.Extra key, of a token's
// version. The value in Extra is an int64.
const TokenVersionKey = "token_version"

// TokenVersionSource returns the user's current token version. enforced is
// false when the database has none to compare with.
type TokenVersionSource func(ctx context.Context, userID string) (version int64, enforced bool, err error)

// errTokenCheck is what a caller sees when the version cannot be read. It is not
// ErrInvalidToken, so the answer is a server error and the client keeps its login.
var errTokenCheck = errors.New("the token cannot be checked right now, try again")

// RequireCurrentTokenVersion refuses a token the given verifier accepts when a
// password reset has ended it.
func RequireCurrentTokenVersion(verify sdkauth.TokenVerifier, current TokenVersionSource) sdkauth.TokenVerifier {
	return func(ctx context.Context, token string, req *http.Request) (*sdkauth.TokenInfo, error) {
		info, err := verify(ctx, token, req)
		if err != nil {
			return nil, err
		}
		version, enforced, err := current(ctx, info.UserID)
		if err != nil {
			fmt.Fprintf(os.Stderr, "[liz-whiteboard MCP] Cannot read the token version: %v\n", err)
			return nil, errTokenCheck
		}
		if enforced {
			if claimed, _ := info.Extra[TokenVersionKey].(int64); claimed != version {
				return nil, fmt.Errorf("%w: the token was issued before a password reset", sdkauth.ErrInvalidToken)
			}
		}
		return info, nil
	}
}

// DatabaseTokenVersion reads the version from the app's database. An app from
// before the column leaves nothing to compare with; the check starts by itself
// once the app has added it. A user that is not stored has version 0.
func DatabaseTokenVersion(ctx context.Context, userID string) (int64, bool, error) {
	var version int64
	// Qualified: SQLite reads an unknown quoted name as a string, not an error.
	err := db.Pool().QueryRow(ctx,
		`SELECT u.tokenVersion FROM "User" u WHERE u.id = ?`, userID).Scan(&version)
	switch {
	case err == nil:
		return version, true, nil
	case errors.Is(err, sql.ErrNoRows):
		return 0, true, nil
	}
	var columns, versionColumns int
	if probe := db.Pool().QueryRow(ctx,
		`SELECT COUNT(*), COALESCE(SUM(name = 'tokenVersion'), 0) FROM pragma_table_info('User')`,
	).Scan(&columns, &versionColumns); probe != nil {
		return 0, false, err
	}
	if columns > 0 && versionColumns == 0 {
		return 0, false, nil
	}
	return 0, false, err
}

// tokenVersionClaim is the version a token's claims carry: 0 when absent, an
// error when it is not a whole number.
func tokenVersionClaim(claims map[string]any) (int64, error) {
	raw, present := claims[TokenVersionKey]
	if !present {
		return 0, nil
	}
	number, ok := raw.(float64)
	if !ok || number != math.Trunc(number) {
		return 0, fmt.Errorf("%w: %s claim is not a whole number", sdkauth.ErrInvalidToken, TokenVersionKey)
	}
	return int64(number), nil
}
