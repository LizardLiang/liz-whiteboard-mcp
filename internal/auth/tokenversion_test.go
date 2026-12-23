package auth_test

import (
	"context"
	"database/sql"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	sdkauth "github.com/modelcontextprotocol/go-sdk/auth"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/auth"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/db"
)

// appDB opens a temporary database for the MCP server and returns a second
// connection that plays the app, having run the schema.
func appDB(t *testing.T, schema ...string) *sql.DB {
	t.Helper()
	path := filepath.ToSlash(filepath.Join(t.TempDir(), "app.db"))
	app, err := sql.Open("sqlite", path)
	require.NoError(t, err)
	t.Cleanup(func() { app.Close() })
	for _, statement := range append([]string{"PRAGMA journal_mode=WAL"}, schema...) {
		_, err := app.Exec(statement)
		require.NoError(t, err)
	}
	db.Close()
	t.Setenv("DATABASE_URL", "file:"+path)
	_, err = db.Connect(context.Background())
	require.NoError(t, err)
	t.Cleanup(db.Close)
	return app
}

const (
	userTableNew = `CREATE TABLE "User" ("id" TEXT PRIMARY KEY, "tokenVersion" INTEGER NOT NULL DEFAULT 0)`
	userTableOld = `CREATE TABLE "User" ("id" TEXT PRIMARY KEY)`
)

type tokenFactory func(sub string, version any) string

func versionedVerifier(t *testing.T) (sdkauth.TokenVerifier, tokenFactory) {
	t.Helper()
	kp := generateTestKeyPair(t, "kid")
	url, _ := jwksServerFor(t, []testKeyPair{kp})
	verifier := auth.RequireCurrentTokenVersion(
		auth.NewJWKSVerifier(url, "aud", ""), auth.DatabaseTokenVersion)
	return verifier, func(sub string, version any) string {
		claims := jwt.MapClaims{
			"iss": url, "aud": "aud", "sub": sub, "scope": "whiteboard",
			"exp": time.Now().Add(time.Hour).Unix(),
		}
		if version != nil {
			claims["token_version"] = version
		}
		tok := jwt.NewWithClaims(jwt.SigningMethodRS256, claims)
		tok.Header["kid"] = kp.kid
		signed, err := tok.SignedString(kp.privateKey)
		require.NoError(t, err)
		return signed
	}
}

func TestTokenVersion_ResetEndsEarlierTokens(t *testing.T) {
	app := appDB(t, userTableNew, `INSERT INTO "User" ("id") VALUES ('owner'), ('other')`)
	verify, token := versionedVerifier(t)
	ctx := context.Background()
	noClaim, versionZero, theirs := token("owner", nil), token("owner", 0), token("other", 0)

	for _, tok := range []string{noClaim, versionZero, theirs} {
		_, err := verify(ctx, tok, nil)
		require.NoError(t, err)
	}

	_, err := app.Exec(`UPDATE "User" SET "tokenVersion" = 1 WHERE "id" = 'owner'`)
	require.NoError(t, err)

	for _, tok := range []string{noClaim, versionZero} {
		_, err := verify(ctx, tok, nil)
		assert.ErrorIs(t, err, sdkauth.ErrInvalidToken)
	}
	_, err = verify(ctx, theirs, nil)
	assert.NoError(t, err)

	info, err := verify(ctx, token("owner", 1), nil)
	require.NoError(t, err)
	assert.Equal(t, int64(1), info.Extra[auth.TokenVersionKey])
}

func TestTokenVersion_ClaimThatIsNoWholeNumberIsRefused(t *testing.T) {
	appDB(t, userTableNew, `INSERT INTO "User" ("id") VALUES ('owner')`)
	verify, token := versionedVerifier(t)
	for _, bad := range []any{"0", 0.5, true} {
		_, err := verify(context.Background(), token("owner", bad), nil)
		assert.ErrorIs(t, err, sdkauth.ErrInvalidToken, "claim %v", bad)
	}
}

// An app from before the column: nothing to compare with, nobody locked out.
func TestTokenVersion_DatabaseWithoutTheColumnAcceptsTokens(t *testing.T) {
	app := appDB(t, userTableOld, `INSERT INTO "User" ("id") VALUES ('owner')`)
	verify, token := versionedVerifier(t)
	_, err := verify(context.Background(), token("owner", nil), nil)
	require.NoError(t, err)

	// The app is upgraded while this server runs: the check starts at once.
	_, err = app.Exec(`ALTER TABLE "User" ADD COLUMN "tokenVersion" INTEGER NOT NULL DEFAULT 0`)
	require.NoError(t, err)
	_, err = app.Exec(`UPDATE "User" SET "tokenVersion" = 1`)
	require.NoError(t, err)
	_, err = verify(context.Background(), token("owner", nil), nil)
	assert.ErrorIs(t, err, sdkauth.ErrInvalidToken)
}

// A read that fails is a server error: the request is refused, and the answer
// does not tell the client that its token is bad.
func TestTokenVersion_ReadErrorIsATemporaryError(t *testing.T) {
	appDB(t) // no User table at all
	verify, token := versionedVerifier(t)
	reached := false
	handler := sdkauth.RequireBearerToken(verify, nil)(http.HandlerFunc(
		func(http.ResponseWriter, *http.Request) { reached = true }))

	req := httptest.NewRequest(http.MethodPost, "/mcp", nil)
	req.Header.Set("Authorization", "Bearer "+token("owner", 0))
	res := httptest.NewRecorder()
	handler.ServeHTTP(res, req)

	assert.False(t, reached)
	assert.Equal(t, http.StatusInternalServerError, res.Code)
	assert.Empty(t, res.Header().Get("WWW-Authenticate"))
	assert.NotContains(t, res.Body.String(), "SQL")
}
