package auth_test

import (
	"context"
	"database/sql"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	sdkauth "github.com/modelcontextprotocol/go-sdk/auth"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/auth"
)

const appVersionTable = `CREATE TABLE "OauthAppVersion" ("userId" TEXT NOT NULL, "appKey" TEXT NOT NULL,
	"version" INTEGER NOT NULL DEFAULT 0, "endedAt" INTEGER NOT NULL, PRIMARY KEY ("userId", "appKey"))`

// revoke is what the app's Settings writes when a user revokes one app.
func revoke(t *testing.T, app *sql.DB, userID, appKey string) {
	t.Helper()
	_, err := app.Exec(`INSERT INTO "OauthAppVersion" VALUES (?, ?, 1, ?)
		ON CONFLICT ("userId", "appKey") DO UPDATE SET "version" = "version" + 1, "endedAt" = excluded."endedAt"`,
		userID, appKey, time.Now().UnixMilli())
	require.NoError(t, err)
}

type claimsFactory func(sub string, extra jwt.MapClaims) string

func appVerifier(t *testing.T) (sdkauth.TokenVerifier, claimsFactory) {
	t.Helper()
	kp := generateTestKeyPair(t, "kid")
	url, _ := jwksServerFor(t, []testKeyPair{kp})
	verifier := auth.RequireCurrentTokenVersion(
		auth.NewJWKSVerifier(url, "aud", ""), auth.DatabaseTokenVersion)
	return verifier, func(sub string, extra jwt.MapClaims) string {
		claims := jwt.MapClaims{
			"iss": url, "aud": "aud", "sub": sub, "scope": "whiteboard",
			"exp": time.Now().Add(time.Hour).Unix(),
		}
		for name, value := range extra {
			claims[name] = value
		}
		tok := jwt.NewWithClaims(jwt.SigningMethodRS256, claims)
		tok.Header["kid"] = kp.kid
		signed, err := tok.SignedString(kp.privateKey)
		require.NoError(t, err)
		return signed
	}
}

func ofApp(key string, version int) jwt.MapClaims {
	return jwt.MapClaims{"app_key": key, "app_version": version, "iat": time.Now().Unix()}
}

func TestAppRevoke_EndsThatAppOfThatUserOnly(t *testing.T) {
	app := appDB(t, userTableNew, appVersionTable, `INSERT INTO "User" ("id") VALUES ('owner'), ('other')`)
	verify, token := appVerifier(t)
	ctx := context.Background()
	mine := token("owner", ofApp("one", 0))
	myOtherApp := token("owner", ofApp("two", 0))
	theirs := token("other", ofApp("one", 0))
	for _, tok := range []string{mine, myOtherApp, theirs} {
		_, err := verify(ctx, tok, nil)
		require.NoError(t, err)
	}

	revoke(t, app, "owner", "one")

	_, err := verify(ctx, mine, nil)
	assert.ErrorIs(t, err, sdkauth.ErrInvalidToken)
	for _, tok := range []string{myOtherApp, theirs} {
		_, err := verify(ctx, tok, nil)
		assert.NoError(t, err)
	}
	// Connected again.
	info, err := verify(ctx, token("owner", ofApp("one", 1)), nil)
	require.NoError(t, err)
	assert.Equal(t, "one", auth.StampOf(info.Extra).AppKey)
	assert.Equal(t, int64(1), auth.StampOf(info.Extra).AppVersion)
}

// A token from before the claim names no app: a revoke by its user ends it when
// it is no newer than the revoke, and one issued later is left alone, so a
// revoke alone locks nobody out of an app server rolled back to a version from
// before the claim. (A password reset does, see the README.)
func TestAppRevoke_TokenThatNamesNoApp(t *testing.T) {
	app := appDB(t, userTableNew, appVersionTable, `INSERT INTO "User" ("id") VALUES ('owner'), ('other')`)
	verify, token := appVerifier(t)
	ctx := context.Background()
	old := jwt.MapClaims{"iat": time.Now().Unix() - 5}
	mine, theirs := token("owner", old), token("other", old)
	_, err := verify(ctx, mine, nil)
	require.NoError(t, err)

	revoke(t, app, "owner", "one")

	_, err = verify(ctx, mine, nil)
	assert.ErrorIs(t, err, sdkauth.ErrInvalidToken)
	_, err = verify(ctx, theirs, nil)
	assert.NoError(t, err)
	_, err = verify(ctx, token("owner", jwt.MapClaims{"iat": time.Now().Unix() + 2}), nil)
	assert.NoError(t, err)
}

// An app from before the table: nothing to compare with, nobody locked out.
func TestAppRevoke_DatabaseWithoutTheTableAcceptsTokens(t *testing.T) {
	app := appDB(t, userTableNew, `INSERT INTO "User" ("id") VALUES ('owner')`)
	verify, token := appVerifier(t)
	ctx := context.Background()
	claimed, unclaimed := token("owner", ofApp("one", 0)), token("owner", nil)
	for _, tok := range []string{claimed, unclaimed} {
		_, err := verify(ctx, tok, nil)
		require.NoError(t, err)
	}

	// The app is upgraded while this server runs: the check starts at once.
	_, err := app.Exec(appVersionTable)
	require.NoError(t, err)
	revoke(t, app, "owner", "one")
	for _, tok := range []string{claimed, unclaimed} {
		_, err := verify(ctx, tok, nil)
		assert.ErrorIs(t, err, sdkauth.ErrInvalidToken)
	}
}

func TestAppRevoke_ReadErrorIsATemporaryError(t *testing.T) {
	// A table that cannot answer the query is not the same as no table.
	appDB(t, userTableNew, `CREATE TABLE "OauthAppVersion" ("other" TEXT)`, `INSERT INTO "User" ("id") VALUES ('owner')`)
	verify, token := appVerifier(t)
	for _, tok := range []string{token("owner", ofApp("one", 0)), token("owner", nil)} {
		handler := sdkauth.RequireBearerToken(verify, nil)(http.HandlerFunc(
			func(http.ResponseWriter, *http.Request) { t.Error("reached") }))
		req := httptest.NewRequest(http.MethodPost, "/mcp", nil)
		req.Header.Set("Authorization", "Bearer "+tok)
		res := httptest.NewRecorder()
		handler.ServeHTTP(res, req)

		assert.Equal(t, http.StatusInternalServerError, res.Code)
		assert.Empty(t, res.Header().Get("WWW-Authenticate"))
	}
}

func TestAppRevoke_MalformedClaimIsRefused(t *testing.T) {
	appDB(t, userTableNew, appVersionTable, `INSERT INTO "User" ("id") VALUES ('owner')`)
	verify, token := appVerifier(t)
	for _, bad := range []jwt.MapClaims{{"app_key": 5}, {"app_version": "0"}, {"app_version": 0.5}} {
		_, err := verify(context.Background(), token("owner", bad), nil)
		assert.ErrorIs(t, err, sdkauth.ErrInvalidToken, "claims %v", bad)
	}
}
