// Package auth — TokenVerifier implementations for the MCP resource server.
//
// Phase 3 (this file): NewJWKSVerifier(issuer, audience string) is the production
// TokenVerifier. It:
//   - Fetches JWKS from {issuer}/.well-known/jwks.json
//   - Caches RS256 public keys (5-min TTL) and refetches on unknown kid (rotation)
//   - Validates RS256 signature, iss == issuer, aud contains audience (RFC 8707),
//     exp/nbf/iat, algorithm == RS256
//   - Reads sub directly as liz-whiteboard User.id (self-hosted AS sets sub=User.id)
//   - Returns *sdkauth.TokenInfo{UserID: sub, Scopes: scope fields, Expiration: exp}
//
// NewStubVerifier() is DEV-ONLY:
//   - INERT/refuses by default in any normal or production run.
//   - Only accepts a single hardcoded developer test token when BOTH:
//     MCP_DEV_AUTH=stub   (explicit opt-in; must never be set in production)
//     MCP_DEV_STUB_TOKEN=<token>   (the specific token to accept)
//   - Returns TokenInfo{UserID: MCP_DEV_USER_ID (or "dev-user" if unset)}.
//
// WARNING: Do NOT set MCP_DEV_AUTH=stub in production or staging environments.
package auth

import (
	"context"
	"crypto/rsa"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"
	sdkauth "github.com/modelcontextprotocol/go-sdk/auth"
)

// stubTokenTTL is the lifetime granted to dev stub tokens. Long enough that
// developers aren't constantly refreshing, short enough that it exercises the
// expiry path in tests.
const stubTokenTTL = 24 * time.Hour

// NewStubVerifier returns the Phase-2 DEV-ONLY TokenVerifier.
//
// In a normal (non-dev-stub) run this verifier rejects every token with
// ErrInvalidToken — the middleware will emit 401 for every request.
//
// To enable the stub:
//
//	export MCP_DEV_AUTH=stub
//	export MCP_DEV_STUB_TOKEN=<your-dev-token>
//	export MCP_DEV_USER_ID=<liz-whiteboard-user-id>   # optional, defaults to "dev-user"
//
// Phase 3: use NewJWKSVerifier(issuer, audience string) for production.
// Stub is kept only for local dev (MCP_DEV_AUTH=stub).
func NewStubVerifier() sdkauth.TokenVerifier {
	return func(ctx context.Context, token string, _ *http.Request) (*sdkauth.TokenInfo, error) {
		// Safety check #1: stub mode must be explicitly opted into.
		if os.Getenv("MCP_DEV_AUTH") != "stub" {
			// Normal / production path — always refuse.
			return nil, fmt.Errorf("%w: no token verifier configured (Phase 3 not yet implemented)", sdkauth.ErrInvalidToken)
		}

		// Safety check #2: a specific token must be configured.
		stubToken := os.Getenv("MCP_DEV_STUB_TOKEN")
		if stubToken == "" {
			return nil, fmt.Errorf("%w: MCP_DEV_AUTH=stub requires MCP_DEV_STUB_TOKEN to be set", sdkauth.ErrInvalidToken)
		}

		// Constant-time comparison so the dev stub doesn't model a timing-leaky check.
		if subtle.ConstantTimeCompare([]byte(token), []byte(stubToken)) != 1 {
			return nil, fmt.Errorf("%w: token does not match MCP_DEV_STUB_TOKEN", sdkauth.ErrInvalidToken)
		}

		// Resolve the dev user id.
		userID := os.Getenv("MCP_DEV_USER_ID")
		if userID == "" {
			userID = "dev-user"
		}

		return &sdkauth.TokenInfo{
			UserID:     userID,
			Scopes:     []string{"whiteboard"},
			Expiration: time.Now().Add(stubTokenTTL),
		}, nil
	}
}

// ──────────────────────────────────────────────────────────────────────────────
// Phase 3: JWKS-backed JWT verifier (production path)
// ──────────────────────────────────────────────────────────────────────────────

// jwksCacheTTL is how long we consider a fetched JWKS to be fresh.
const jwksCacheTTL = 5 * time.Minute

// jwksMissWait is how long after a fetch that did not bring the asked-for kid
// no further fetch is made. Anyone can send a token with a
// made-up kid, so each must not cost the Authorization Server a request. A
// rotated key is picked up by the first request after the wait.
const jwksMissWait = 10 * time.Second

// jwksFailWait is the same after a fetch that failed. It is short: the
// Authorization Server may just be starting, and good tokens are refused until
// a fetch succeeds.
const jwksFailWait = time.Second

// jwksFetch is one fetch that every request arriving meanwhile waits for.
type jwksFetch struct {
	done chan struct{} // closed when err is set
	err  error
}

// jwksEntry holds one parsed RSA public key from a JWKS document.
type jwksEntry struct {
	key *rsa.PublicKey
}

// jwksCache fetches and caches the RS256 public keys from a JWKS endpoint.
// Concurrent-safe; mu guards everything below it and is not held during a fetch.
type jwksCache struct {
	mu        sync.Mutex
	keys      map[string]jwksEntry // kid → entry
	fetchedAt time.Time
	jwksURL   string
	client    *http.Client
	now       func() time.Time
	fetching  *jwksFetch // the running fetch, or nil
	waitUntil time.Time  // no new fetch before this
	lastErr   error      // the last fetch's error, nil when it succeeded
}

func newJWKSCache(jwksURL string) *jwksCache {
	return &jwksCache{
		jwksURL: jwksURL,
		client:  &http.Client{Timeout: 10 * time.Second},
		keys:    make(map[string]jwksEntry),
		now:     time.Now,
	}
}

// rawJWKSDocument mirrors the subset of the JWKS JSON we care about.
type rawJWKSDocument struct {
	Keys []struct {
		Kty string `json:"kty"`
		Kid string `json:"kid"`
		Use string `json:"use"`
		Alg string `json:"alg"`
		N   string `json:"n"` // base64url-encoded modulus
		E   string `json:"e"` // base64url-encoded exponent
	} `json:"keys"`
}

// getKey returns the RSA public key for kid, fetching the JWKS if needed.
//
//   - Cache hit and fresh: returned at once.
//   - Cache miss or expired: wait for the running fetch, or start one, unless
//     the last one missed less than jwksMissWait, or failed less than
//     jwksFailWait, ago.
//   - No fetch, or a fetch that failed, with a stale key for kid: the stale key
//     (the JWKS endpoint may be down for a moment).
//   - Otherwise ErrInvalidToken.
func (c *jwksCache) getKey(ctx context.Context, kid string) (*rsa.PublicKey, error) {
	c.mu.Lock()
	entry, ok := c.keys[kid]
	if ok && c.now().Sub(c.fetchedAt) < jwksCacheTTL {
		c.mu.Unlock()
		return entry.key, nil
	}
	fetch := c.fetching
	if fetch == nil && !c.now().Before(c.waitUntil) {
		fetch = &jwksFetch{done: make(chan struct{})}
		c.fetching = fetch
		// Others wait for this fetch too, so it does not end with this request.
		go c.run(context.WithoutCancel(ctx), fetch, kid)
	}
	var err error
	if fetch == nil {
		err = c.lastErr // inside the wait: why there is nothing newer
	}
	c.mu.Unlock()

	if fetch != nil {
		select {
		case <-fetch.done:
			err = fetch.err
		case <-ctx.Done():
			err = ctx.Err()
		}
		if err == nil {
			c.mu.Lock()
			entry, ok = c.keys[kid]
			c.mu.Unlock()
		}
	}

	switch {
	case ok:
		return entry.key, nil
	case err != nil:
		return nil, fmt.Errorf("%w: cannot fetch JWKS: %v", sdkauth.ErrInvalidToken, err)
	}
	return nil, fmt.Errorf("%w: unknown signing key kid=%q (not found in JWKS)", sdkauth.ErrInvalidToken, kid)
}

// run makes one fetch, started for kid, and releases those waiting for it.
func (c *jwksCache) run(ctx context.Context, fetch *jwksFetch, kid string) {
	fetch.err = c.refresh(ctx)

	c.mu.Lock()
	defer c.mu.Unlock()
	c.lastErr = fetch.err
	if fetch.err != nil {
		c.waitUntil = c.now().Add(jwksFailWait)
	} else if _, found := c.keys[kid]; !found {
		c.waitUntil = c.now().Add(jwksMissWait)
	}
	c.fetching = nil
	close(fetch.done)
}

// refresh downloads and parses the JWKS document, replacing the in-memory cache.
func (c *jwksCache) refresh(ctx context.Context) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.jwksURL, nil)
	if err != nil {
		return fmt.Errorf("build request: %w", err)
	}
	req.Header.Set("Accept", "application/json")

	resp, err := c.client.Do(req)
	if err != nil {
		return fmt.Errorf("GET %s: %w", c.jwksURL, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("JWKS endpoint returned HTTP %d", resp.StatusCode)
	}

	var doc rawJWKSDocument
	if err := json.NewDecoder(resp.Body).Decode(&doc); err != nil {
		return fmt.Errorf("decode JWKS: %w", err)
	}

	parsed := make(map[string]jwksEntry, len(doc.Keys))
	for _, k := range doc.Keys {
		if k.Kty != "RSA" {
			continue // skip non-RSA keys (e.g., EC keys we don't support)
		}
		if k.Use != "" && k.Use != "sig" {
			continue // skip encryption keys
		}
		if k.Alg != "" && k.Alg != "RS256" {
			continue // skip non-RS256 algorithms
		}
		pub, err := parseRSAPublicKey(k.N, k.E)
		if err != nil {
			continue // skip malformed keys rather than failing the whole fetch
		}
		parsed[k.Kid] = jwksEntry{key: pub}
	}

	c.mu.Lock()
	c.keys = parsed
	c.fetchedAt = c.now()
	c.mu.Unlock()

	return nil
}

// parseRSAPublicKey decodes the base64url-encoded modulus (n) and exponent (e)
// from a JWK and returns a *rsa.PublicKey.
func parseRSAPublicKey(nB64, eB64 string) (*rsa.PublicKey, error) {
	nBytes, err := base64.RawURLEncoding.DecodeString(nB64)
	if err != nil {
		return nil, fmt.Errorf("decode modulus: %w", err)
	}
	eBytes, err := base64.RawURLEncoding.DecodeString(eB64)
	if err != nil {
		return nil, fmt.Errorf("decode exponent: %w", err)
	}
	if len(eBytes) == 0 {
		return nil, fmt.Errorf("empty exponent")
	}

	var eInt int
	for _, b := range eBytes {
		eInt = eInt<<8 | int(b)
	}
	if eInt < 2 {
		return nil, fmt.Errorf("exponent too small: %d", eInt)
	}

	return &rsa.PublicKey{
		N: new(big.Int).SetBytes(nBytes),
		E: eInt,
	}, nil
}

// Clock-skew leeways for access-token time claims. RFC 7519 §4.1.4 and §4.1.5
// let a verifier allow "some small leeway, usually no more than a few minutes,
// to account for clock skew".
//
// notBeforeLeeway applies to nbf (iat is not checked). The Authorization
// Server runs in another container and sets nbf = iat = its own "now". On the
// WSL2 dev host the shared kernel clock was measured stepping +14.7 s for
// about 200 ms every 5 s (2026-11-12), so a token minted inside a step carried
// an nbf 14.7 s ahead of the verifier and failed with "token is not valid
// yet". 30 s covers that step twice over. Accepting a token early is low risk: the AS never
// issues a token with a future nbf.
//
// expiryLeeway applies to exp and stays small, so the skew allowance never
// keeps an expired token alive for longer than a few seconds. The go-sdk
// rejects a token whose TokenInfo.Expiration is past, so the verifier adds
// expiryLeeway to Expiration; that makes the leeway real end to end.
const (
	notBeforeLeeway = 30 * time.Second
	expiryLeeway    = 5 * time.Second
)

// NewJWKSVerifier returns a production TokenVerifier that validates RS256 JWTs
// issued by the self-hosted Authorization Server.
//
// Parameters:
//   - issuer:   the AS's issuer URL (must match the iss claim in every token,
//     e.g. "http://localhost:3000" or the public gateway "https://app.example").
//   - audience: the canonical MCP resource URI this RS expects in the aud claim
//     (e.g. "http://localhost:3011/mcp").  MUST match MCP_RESOURCE_URI on the
//     AS side so token audience binding (RFC 8707) is satisfied.
//   - jwksURL:  where to FETCH the JWKS. Normally {issuer}/.well-known/jwks.json,
//     but split-horizon / reverse-proxy deployments (the AS and RS behind one
//     public domain, reached over an internal network) need an internal URL here
//     while `issuer` stays the public value used to validate the iss claim.
//
// Validation performed on each token:
//  1. Algorithm must be RS256 (rejects HS256, ES256, "none", etc.)
//  2. Signature verified against the JWKS public key matching the token's kid.
//  3. iss == issuer (exact string match).
//  4. aud contains audience (RFC 8707 — the AS may include additional audiences;
//     we require our own is present).
//  5. exp not in the past, within expiryLeeway (token not expired).
//  6. nbf not in the future, within notBeforeLeeway (token valid yet, if present).
//
// A password reset and a revoke are checked by RequireCurrentTokenVersion
// (tokenversion.go).
//
// On any failure the error wraps sdkauth.ErrInvalidToken → middleware emits 401.
func NewJWKSVerifier(issuer, audience, jwksURL string) sdkauth.TokenVerifier {
	if jwksURL == "" {
		jwksURL = strings.TrimRight(issuer, "/") + "/.well-known/jwks.json"
	}
	cache := newJWKSCache(jwksURL)

	return func(ctx context.Context, tokenStr string, _ *http.Request) (*sdkauth.TokenInfo, error) {
		// Parse and validate the JWT. The keyfunc is called by the parser to
		// retrieve the public key; we use it to drive the JWKS cache lookup.
		token, err := jwt.Parse(tokenStr,
			func(t *jwt.Token) (interface{}, error) {
				// Reject any algorithm that is not RS256 before touching the key.
				if _, ok := t.Method.(*jwt.SigningMethodRSA); !ok {
					return nil, fmt.Errorf("%w: unexpected signing algorithm %q (require RS256)",
						sdkauth.ErrInvalidToken, t.Header["alg"])
				}
				kid, _ := t.Header["kid"].(string)
				return cache.getKey(ctx, kid)
			},
			jwt.WithIssuer(issuer),
			jwt.WithAudience(audience),
			jwt.WithValidMethods([]string{"RS256"}),
			jwt.WithExpirationRequired(),
			// golang-jwt applies one leeway to every time claim it checks.
			// It gets the not-before leeway; expiryLeeway below narrows exp.
			jwt.WithLeeway(notBeforeLeeway),
		)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", sdkauth.ErrInvalidToken, err)
		}
		if !token.Valid {
			return nil, fmt.Errorf("%w: token is not valid", sdkauth.ErrInvalidToken)
		}

		claims, ok := token.Claims.(jwt.MapClaims)
		if !ok {
			return nil, fmt.Errorf("%w: unexpected claims type", sdkauth.ErrInvalidToken)
		}
		if exp, err := claims.GetExpirationTime(); err == nil && exp != nil &&
			time.Now().After(exp.Add(expiryLeeway)) {
			return nil, fmt.Errorf("%w: %v", sdkauth.ErrInvalidToken, jwt.ErrTokenExpired)
		}

		// sub = liz-whiteboard User.id (the AS sets sub = User.id directly).
		sub, _ := claims["sub"].(string)
		if sub == "" {
			return nil, fmt.Errorf("%w: missing or empty sub claim", sdkauth.ErrInvalidToken)
		}

		// scope is a space-delimited string per RFC 6749 §3.3, e.g. "whiteboard".
		scopeStr, _ := claims["scope"].(string)
		var scopes []string
		for _, s := range strings.Fields(scopeStr) {
			if s != "" {
				scopes = append(scopes, s)
			}
		}

		// Read exp back for TokenInfo.
		expClaim, err := claims.GetExpirationTime()
		if err != nil || expClaim == nil {
			return nil, fmt.Errorf("%w: missing exp claim", sdkauth.ErrInvalidToken)
		}

		stamp, err := stampClaims(claims)
		if err != nil {
			return nil, err
		}

		return &sdkauth.TokenInfo{
			UserID: sub,
			Scopes: scopes,
			Extra:  stamp,
			// The go-sdk's RequireBearerToken rejects a token once Expiration is
			// past, with no leeway of its own. Adding expiryLeeway here makes
			// the RFC 7519 §4.1.4 leeway real end to end.
			Expiration: expClaim.Time.Add(expiryLeeway),
		}, nil
	}
}
