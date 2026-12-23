// A password reset in the app ends every token issued before it, and revoking
// one app in the app's Settings ends the tokens that app holds for that user.
//
// The app keeps two counters: User.tokenVersion, raised by a reset, and
// OauthAppVersion per user and app, raised by a revoke. It writes their values
// into the `token_version`, `app_key` and `app_version` claims of every token it
// signs. This server reads the same database, so it compares them on every
// request and again right before a handler runs. A token with no claim is
// version 0, the value everything has until it is first raised. A token with no
// `app_key` names no app: any revoke by its user ends it when it was issued no
// later than that revoke.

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

// The claims of a token's stamp, and their TokenInfo.Extra keys. In Extra the
// app key is a string and the others are int64.
const (
	TokenVersionKey = "token_version"
	AppKeyKey       = "app_key"
	AppVersionKey   = "app_version"
	IssuedAtKey     = "token_iat"
)

// RecheckKey is the TokenInfo.Extra key of a func(context.Context) error that
// compares the same token again.
const RecheckKey = "recheck"

// Stamp is what a verified access token is compared by.
type Stamp struct {
	TokenVersion int64
	// AppKey is empty for a token that names no app.
	AppKey     string
	AppVersion int64
	// IssuedAt is the iat claim in Unix seconds, 0 when absent.
	IssuedAt int64
}

// StampOf is the stamp a verifier put in Extra.
func StampOf(extra map[string]any) Stamp {
	var stamp Stamp
	stamp.TokenVersion, _ = extra[TokenVersionKey].(int64)
	stamp.AppKey, _ = extra[AppKeyKey].(string)
	stamp.AppVersion, _ = extra[AppVersionKey].(int64)
	stamp.IssuedAt, _ = extra[IssuedAtKey].(int64)
	return stamp
}

// TokenVersionSource reports whether a reset or a revoke has left the token
// standing. What the database has no record of is not enforced.
type TokenVersionSource func(ctx context.Context, userID string, stamp Stamp) (current bool, err error)

// errTokenCheck is what a caller sees when the versions cannot be read. It is not
// ErrInvalidToken, so the answer is a server error and the client keeps its login.
var errTokenCheck = errors.New("the token cannot be checked right now, try again")

// RequireCurrentTokenVersion refuses a token the given verifier accepts when a
// password reset or a revoke has ended it.
func RequireCurrentTokenVersion(verify sdkauth.TokenVerifier, current TokenVersionSource) sdkauth.TokenVerifier {
	return func(ctx context.Context, token string, req *http.Request) (*sdkauth.TokenInfo, error) {
		info, err := verify(ctx, token, req)
		if err != nil {
			return nil, err
		}
		userID, stamp := info.UserID, StampOf(info.Extra)
		check := func(ctx context.Context) error {
			ok, err := current(ctx, userID, stamp)
			if err != nil {
				fmt.Fprintf(os.Stderr, "[liz-whiteboard MCP] Cannot read the token version: %v\n", err)
				return errTokenCheck
			}
			if !ok {
				return fmt.Errorf("%w: the token was ended by a password reset or a revoke", sdkauth.ErrInvalidToken)
			}
			return nil
		}
		if err := check(ctx); err != nil {
			return nil, err
		}
		if info.Extra == nil {
			info.Extra = map[string]any{}
		}
		info.Extra[RecheckKey] = check
		return info, nil
	}
}

// DatabaseTokenVersion compares the stamp with the app's database. An app from
// before the column or the table leaves nothing to compare with; the check
// starts by itself once the app has added it. A user that is not stored has
// version 0.
func DatabaseTokenVersion(ctx context.Context, userID string, stamp Stamp) (bool, error) {
	version, enforced, err := userTokenVersion(ctx, userID)
	if err != nil {
		return false, err
	}
	if enforced && stamp.TokenVersion != version {
		return false, nil
	}
	return appStillConnected(ctx, userID, stamp)
}

func userTokenVersion(ctx context.Context, userID string) (int64, bool, error) {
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

func appStillConnected(ctx context.Context, userID string, stamp Stamp) (bool, error) {
	var value sql.NullInt64
	var err error
	if stamp.AppKey != "" {
		err = db.Pool().QueryRow(ctx,
			`SELECT a.version FROM "OauthAppVersion" a WHERE a.userId = ? AND a.appKey = ?`,
			userID, stamp.AppKey).Scan(&value)
		if errors.Is(err, sql.ErrNoRows) {
			err = nil
		}
		if err == nil {
			return stamp.AppVersion == value.Int64, nil
		}
	} else {
		// The time of the user's last revoke, in milliseconds.
		err = db.Pool().QueryRow(ctx,
			`SELECT MAX(a.endedAt) FROM "OauthAppVersion" a WHERE a.userId = ?`,
			userID).Scan(&value)
		if err == nil {
			return !value.Valid || stamp.IssuedAt > value.Int64/1000, nil
		}
	}
	var tables int
	if probe := db.Pool().QueryRow(ctx,
		`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'OauthAppVersion'`,
	).Scan(&tables); probe == nil && tables == 0 {
		return true, nil
	}
	return false, err
}

// wholeClaim is a claim that must be a whole number: 0 when absent.
func wholeClaim(claims map[string]any, name string) (int64, error) {
	raw, present := claims[name]
	if !present {
		return 0, nil
	}
	number, ok := raw.(float64)
	if !ok || number != math.Trunc(number) {
		return 0, fmt.Errorf("%w: %s claim is not a whole number", sdkauth.ErrInvalidToken, name)
	}
	return int64(number), nil
}

// stampClaims is the stamp a token's claims carry, as TokenInfo.Extra.
func stampClaims(claims map[string]any) (map[string]any, error) {
	version, err := wholeClaim(claims, TokenVersionKey)
	if err != nil {
		return nil, err
	}
	appVersion, err := wholeClaim(claims, AppVersionKey)
	if err != nil {
		return nil, err
	}
	appKey, ok := claims[AppKeyKey].(string)
	if _, present := claims[AppKeyKey]; present && !ok {
		return nil, fmt.Errorf("%w: %s claim is not a string", sdkauth.ErrInvalidToken, AppKeyKey)
	}
	// iat is a NumericDate, which may have a fraction (RFC 7519 §2).
	issuedAt, _ := claims["iat"].(float64)
	return map[string]any{
		TokenVersionKey: version,
		AppKeyKey:       appKey,
		AppVersionKey:   appVersion,
		IssuedAtKey:     int64(issuedAt),
	}, nil
}
