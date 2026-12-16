package appapi

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/collabtoken"
	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

// Issue boards ride the app's POST /api/issue-boards route, never the socket:
// an issue board has no collaboration namespace an agent could write through,
// and the route re-checks the caller's project role on every operation, so the
// MCP side holds no copy of the issue tables.
//
// Env vars consumed (read at call time, not init):
//
//	LIZ_ISSUE_BOARD_API_URL  URL of the app's issue-board route
//	                         (default: http://localhost:3000/api/issue-boards)
const defaultIssueBoardAPIURL = "http://localhost:3000/api/issue-boards"

func issueBoardAPIURL() string {
	if url := os.Getenv("LIZ_ISSUE_BOARD_API_URL"); url != "" {
		return url
	}
	return defaultIssueBoardAPIURL
}

// maxIssueReplyBytes bounds how much of a reply is read: a full board listing
// is the largest legitimate answer.
const maxIssueReplyBytes = 4 << 20

// IssueBoardCall sends one operation (body["op"]) to the route and returns the
// decoded JSON object of the reply. The acting user is the collab JWT's subject.
func IssueBoardCall(ctx context.Context, userID string, body map[string]any) (map[string]any, error) {
	token, err := collabtoken.Get(ctx, userID)
	if err != nil {
		return nil, mcperr.New(mcperr.ConnectionError,
			"Could not obtain a collaboration credential from the liz-whiteboard app. "+
				"Check that the app is running and that MCP_CLIENT_SECRET matches the app's.")
	}
	return issueBoardCall(ctx, token, body)
}

// issueBoardCall is IssueBoardCall with the credential already in hand, so a
// test can run without an Authorization Server.
func issueBoardCall(ctx context.Context, token string, body map[string]any) (map[string]any, error) {
	payload, err := json.Marshal(body)
	if err != nil {
		return nil, mcperr.New(mcperr.InternalError, "Could not encode the issue board request.")
	}

	url := issueBoardAPIURL()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(payload))
	if err != nil {
		return nil, mcperr.New(mcperr.InternalError, "Could not build the issue board request.")
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+token)

	resp, err := client.Do(req)
	if err != nil {
		return nil, mcperr.New(mcperr.ConnectionError,
			fmt.Sprintf("Cannot reach the liz-whiteboard app at %s. "+
				"Start the app, or set LIZ_ISSUE_BOARD_API_URL to its address.", url))
	}
	defer resp.Body.Close()

	raw, _ := io.ReadAll(io.LimitReader(resp.Body, maxIssueReplyBytes))
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return nil, issueStatusError(resp.StatusCode, url, raw)
	}

	var decoded map[string]any
	if err := json.Unmarshal(raw, &decoded); err != nil || decoded == nil {
		return nil, mcperr.New(mcperr.ConnectionError,
			fmt.Sprintf("The liz-whiteboard app at %s returned an unreadable issue board response.", url))
	}
	return decoded, nil
}

// routeMessage is the caller-safe sentence the route puts in `message` for a
// refusal it chose to explain (400, 404, 409). It is cut to 300 characters, and
// 401, 403 and 5xx replies never use it.
func routeMessage(raw []byte, fallback string) string {
	var env struct {
		Message string `json:"message"`
	}
	if json.Unmarshal(raw, &env) != nil || env.Message == "" {
		return fallback
	}
	if r := []rune(env.Message); len(r) > 300 {
		return string(r[:300])
	}
	return env.Message
}

func issueStatusError(status int, url string, raw []byte) error {
	switch status {
	case http.StatusBadRequest:
		return mcperr.New(mcperr.ValidationError, routeMessage(raw, "The app refused the issue board request."))
	case http.StatusUnauthorized:
		return mcperr.New(mcperr.SessionExpired,
			"The liz-whiteboard app rejected this server's collaboration credential. "+
				"Check that MCP_CLIENT_SECRET, OAUTH_ISSUER, and COLLAB_RESOURCE_URI match the app's values.")
	case http.StatusForbidden:
		return mcperr.New(mcperr.Forbidden,
			"You do not have the project role this action needs (VIEWER to read, EDITOR to change issue boards), or the id does not exist.")
	case http.StatusNotFound:
		return mcperr.New(mcperr.NotFound, routeMessage(raw, "Not found."))
	case http.StatusConflict:
		return mcperr.New(mcperr.ValidationError,
			routeMessage(raw, "The issue changed since you read it.")+" Re-read it with issue_list and retry.")
	case http.StatusTooManyRequests:
		return mcperr.New(mcperr.ConnectionError, "The app is rate limiting issue board requests. Retry in a minute.")
	default:
		return mcperr.New(mcperr.ConnectionError,
			fmt.Sprintf("The liz-whiteboard app at %s returned HTTP %d for an issue board request.", url, status))
	}
}
