package appapi

import (
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/collabtoken"
	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

// credentialError is what the agent is told when no collaboration credential
// could be had for a call to the app.
func credentialError(err error) error {
	if advice, limited := collabtoken.WaitAdvice(err); limited {
		return mcperr.New(mcperr.ConnectionError, advice)
	}
	return mcperr.New(mcperr.ConnectionError,
		"Could not obtain a collaboration credential from the liz-whiteboard app. "+
			"Check that the app is running and that MCP_CLIENT_SECRET matches the app's.")
}