package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestClientSecretProblem(t *testing.T) {
	for _, ok := range []string{"", strings.Repeat("k", 32), strings.Repeat("k", 48)} {
		assert.Empty(t, clientSecretProblem(ok))
	}
	// The last one is 16 characters in 64 bytes: characters count, as in the app.
	for _, short := range []string{"x", "<shared-with-the-app>", strings.Repeat("k", 31), strings.Repeat("\U0001F511", 16)} {
		assert.Equal(t,
			`MCP_CLIENT_SECRET is shorter than 32 characters. Make one with "openssl rand -hex 32" and set the same value on the app and on this server.`,
			clientSecretProblem(short))
	}
}

// The server itself must not start: run main in a child process.
func TestMain_RefusesToStartWithAShortClientSecret(t *testing.T) {
	if os.Getenv("MCP_TEST_RUN_MAIN") == "1" {
		main()
		return
	}
	// A database that cannot be opened ends the child if the check lets it pass.
	child := exec.Command(os.Args[0], "-test.run=^TestMain_RefusesToStartWithAShortClientSecret$")
	child.Env = append(os.Environ(),
		"MCP_TEST_RUN_MAIN=1",
		"MCP_CLIENT_SECRET=short-secret-value",
		"DATABASE_URL="+filepath.Join(t.TempDir(), "none", "app.db"))

	out, err := child.CombinedOutput()

	var exit *exec.ExitError
	assert.ErrorAs(t, err, &exit)
	assert.Contains(t, string(out), "Fatal: MCP_CLIENT_SECRET is shorter than 32 characters.")
	assert.NotContains(t, string(out), "short-secret-value")
}
