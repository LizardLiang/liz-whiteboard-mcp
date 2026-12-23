// Package collabtoken fetches and caches collab-audience JWTs from the
// Authorization Server.
//
// The MCP server is a confidential client. Per request (per user), it calls
// POST <COLLAB_TOKEN_URL> with its client_id + client_secret and the acting
// userId, and receives a short-lived JWT (exp=120s) with:
//
//	iss=AS issuer, aud=COLLAB_RESOURCE_URI, sub=userId
//
// The JWT is cached per user, access token version and app for (exp - 30s), to
// avoid a round-trip on every socket connection. The collab server validates this JWT via the AS public key.
//
// Env vars consumed (read at call time, not init):
//
//	COLLAB_TOKEN_URL   URL of the AS collab-token endpoint
//	                   (default: http://localhost:3000/api/collab-token)
//	MCP_CLIENT_ID      client_id for this MCP server (default: mcp-server)
//	MCP_CLIENT_SECRET  client_secret for this MCP server (required in prod,
//	                   at least 32 characters)
//
// Security: the secret is sent only over the server-to-server channel to the
// AS (localhost in practice). It is never forwarded to the collab server.
//
// This package is deliberately separate from internal/socket. Two callers need
// the same credential for two different transports: the Socket.IO dial in
// internal/socket and the HTTP call in internal/appapi. Leaving it in
// internal/socket would force the HTTP client to import the Socket.IO package
// for nothing but a token.
package collabtoken

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/sync/singleflight"
)

// collabCacheEntry holds one cached collab-audience JWT.
type collabCacheEntry struct {
	token     string
	expiresAt time.Time // when the cached entry should be refreshed
}

// collabTokenState holds the JWT cache, the shared HTTP client, and a
// singleflight group to deduplicate concurrent AS fetches for the same cache key.
type collabTokenState struct {
	mu      sync.Mutex
	tokens  map[string]collabCacheEntry
	client  *http.Client
	sfGroup singleflight.Group
}

var collabState = &collabTokenState{
	tokens: make(map[string]collabCacheEntry),
	client: &http.Client{Timeout: 5 * time.Second},
}

// rateLimited is the endpoint's 429. wait is its Retry-After header.
type rateLimited struct{ wait string }

func (*rateLimited) Error() string { return "collab-token endpoint returned HTTP 429" }

// WaitAdvice returns what to tell the agent when err, from Get, is the app's
// rate limit.
func WaitAdvice(err error) (string, bool) {
	var limited *rateLimited
	if !errors.As(err, &limited) {
		return "", false
	}
	seconds, parseErr := strconv.Atoi(strings.TrimSpace(limited.wait))
	if parseErr != nil || seconds < 1 {
		seconds = 60
	}
	return fmt.Sprintf("The liz-whiteboard app is rate limiting this server's credential requests. Retry in %d seconds.", seconds), true
}

// collabTokenResponse mirrors the JSON body returned by /api/collab-token.
type collabTokenResponse struct {
	Token     string `json:"token"`
	ExpiresIn int    `json:"expires_in"` // seconds
}

// collabFetchResult carries the token and TTL out of the singleflight closure.
type collabFetchResult struct {
	token     string
	expiresIn int
}

type tokenVersionKey struct{}

// WithTokenVersion records the version of the access token a request is acting
// on (see auth.TokenVersionKey). The AS refuses to mint for a version a
// password reset has ended.
func WithTokenVersion(ctx context.Context, version int64) context.Context {
	return context.WithValue(ctx, tokenVersionKey{}, version)
}

// TokenVersion returns the version recorded by WithTokenVersion.
func TokenVersion(ctx context.Context) (int64, bool) {
	version, ok := ctx.Value(tokenVersionKey{}).(int64)
	return version, ok
}

type appKey struct{}

// App is what the access token a request is acting on says about the app it was
// issued to. Key is empty for a token that names no app; IssuedAt then tells the
// AS how old it is. The AS refuses to mint for an app the user has revoked.
type App struct {
	Key      string
	Version  int64
	IssuedAt int64
}

// WithApp records the app of the access token a request is acting on.
func WithApp(ctx context.Context, app App) context.Context {
	return context.WithValue(ctx, appKey{}, app)
}

// AppScope keeps apart what was made for different apps: nothing made with one
// app's token may serve another's, or it would outlive a revoke of the first.
// Empty when no app was recorded.
func AppScope(ctx context.Context) string {
	app, ok := ctx.Value(appKey{}).(App)
	switch {
	case !ok:
		return ""
	case app.Key != "":
		return app.Key + "\x00" + strconv.FormatInt(app.Version, 10)
	default:
		return "\x00" + strconv.FormatInt(app.IssuedAt, 10)
	}
}

// cacheKey keeps one cached token per user, access token version and app. A user
// id holds no NUL, so Flush finds every entry of a user by prefix.
func cacheKey(ctx context.Context, userID string) string {
	key := userID
	if version, ok := TokenVersion(ctx); ok {
		key += "\x00" + strconv.FormatInt(version, 10)
	}
	if scope := AppScope(ctx); scope != "" {
		key += "\x00" + scope
	}
	return key
}

// Get returns a valid collab-audience JWT for the given userId.
// On cache hit (≥30s remaining), returns the cached token.
// On miss, fetches from the AS and caches the result. Concurrent callers for
// the same userID, token version and app are coalesced via singleflight so only
// one AS request fires.
func Get(ctx context.Context, userID string) (string, error) {
	key := cacheKey(ctx, userID)
	collabState.mu.Lock()
	cached, ok := collabState.tokens[key]
	collabState.mu.Unlock()

	// Keep 30s buffer before expiry so the collab server never receives an
	// already-expired (or about-to-expire) JWT.
	if ok && time.Now().Before(cached.expiresAt.Add(-30*time.Second)) {
		return cached.token, nil
	}

	// WARNING-3 fix: coalesce concurrent fetches for the same user via
	// singleflight so only one AS call fires under burst traffic.
	v, err, _ := collabState.sfGroup.Do(key, func() (any, error) {
		// Re-check cache inside the singleflight: a parallel goroutine may have
		// just stored a fresh token while we were waiting to enter.
		collabState.mu.Lock()
		recheck, ok := collabState.tokens[key]
		collabState.mu.Unlock()
		if ok && time.Now().Before(recheck.expiresAt.Add(-30*time.Second)) {
			return &collabFetchResult{token: recheck.token, expiresIn: 0}, nil
		}

		token, expiresIn, err := fetchCollabToken(ctx, userID)
		if err != nil {
			return nil, err
		}

		// Cache with (expiresIn - 30s buffer). If expiresIn ≤ 30 use 1s to force
		// re-fetch immediately on next call.
		cacheTTL := time.Duration(expiresIn)*time.Second - 30*time.Second
		if cacheTTL < time.Second {
			cacheTTL = time.Second
		}

		collabState.mu.Lock()
		dropUnusableLocked()
		collabState.tokens[key] = collabCacheEntry{
			token:     token,
			expiresAt: time.Now().Add(cacheTTL + 30*time.Second),
		}
		collabState.mu.Unlock()

		return &collabFetchResult{token: token, expiresIn: expiresIn}, nil
	})
	if err != nil {
		return "", err
	}

	return v.(*collabFetchResult).token, nil
}

// dropUnusableLocked forgets the tokens Get would no longer hand out. Each
// reconnection of an app makes a new key, so nothing else would remove them. The
// caller holds collabState.mu.
func dropUnusableLocked() {
	now := time.Now()
	for key, entry := range collabState.tokens {
		if !now.Before(entry.expiresAt.Add(-30 * time.Second)) {
			delete(collabState.tokens, key)
		}
	}
}

// fetchCollabToken calls POST COLLAB_TOKEN_URL to obtain a fresh collab JWT.
func fetchCollabToken(ctx context.Context, userID string) (string, int, error) {
	url := os.Getenv("COLLAB_TOKEN_URL")
	if url == "" {
		url = "http://localhost:3000/api/collab-token"
	}
	clientID := os.Getenv("MCP_CLIENT_ID")
	if clientID == "" {
		clientID = "mcp-server"
	}
	clientSecret := os.Getenv("MCP_CLIENT_SECRET")

	fields := map[string]any{
		"client_id":     clientID,
		"client_secret": clientSecret,
		"user_id":       userID,
	}
	// An AS from before token versions ignores the field.
	if version, ok := TokenVersion(ctx); ok {
		fields["token_version"] = version
	}
	if app, ok := ctx.Value(appKey{}).(App); ok {
		if app.Key != "" {
			fields["app_key"] = app.Key
			fields["app_version"] = app.Version
		} else if app.IssuedAt != 0 {
			fields["token_iat"] = app.IssuedAt
		}
	}
	body, err := json.Marshal(fields)
	if err != nil {
		return "", 0, fmt.Errorf("marshal collab token request: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return "", 0, fmt.Errorf("build collab token request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")

	resp, err := collabState.client.Do(req)
	if err != nil {
		return "", 0, fmt.Errorf("POST %s: %w", url, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusTooManyRequests {
		return "", 0, &rateLimited{wait: resp.Header.Get("Retry-After")}
	}
	if resp.StatusCode != http.StatusOK {
		return "", 0, fmt.Errorf("collab-token endpoint returned HTTP %d", resp.StatusCode)
	}

	var result collabTokenResponse
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return "", 0, fmt.Errorf("decode collab token response: %w", err)
	}
	if result.Token == "" {
		return "", 0, fmt.Errorf("collab-token endpoint returned empty token")
	}

	return result.Token, result.ExpiresIn, nil
}

// Flush removes the cached token for a user (used in tests and on
// session_expired events where the token may have been invalidated).
func Flush(userID string) {
	collabState.mu.Lock()
	for key := range collabState.tokens {
		if key == userID || strings.HasPrefix(key, userID+"\x00") {
			delete(collabState.tokens, key)
		}
	}
	collabState.mu.Unlock()
}
