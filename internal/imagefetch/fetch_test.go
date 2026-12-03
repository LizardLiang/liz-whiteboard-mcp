package imagefetch

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestBlocked(t *testing.T) {
	cases := []struct {
		ip      string
		blocked bool
	}{
		{"127.0.0.1", true},
		{"10.1.2.3", true},
		{"172.16.0.5", true},
		{"172.31.255.255", true},
		{"192.168.1.1", true},
		{"169.254.169.254", true},
		{"100.64.0.1", true},
		{"0.0.0.0", true},
		{"224.0.0.1", true},
		{"::1", true},
		{"::", true},
		{"fe80::1", true},
		{"fc00::1", true},
		{"fd12::1", true},
		{"ff02::1", true},
		{"::ffff:127.0.0.1", true},
		{"::ffff:10.0.0.1", true},
		{"::ffff:169.254.169.254", true},
		{"64:ff9b::7f00:1", true},
		{"8.8.8.8", false},
		{"93.184.216.34", false},
		{"2606:4700:4700::1111", false},
		{"::ffff:8.8.8.8", false},
	}
	for _, c := range cases {
		t.Run(c.ip, func(t *testing.T) {
			assert.Equal(t, c.blocked, Blocked(netip.MustParseAddr(c.ip)))
		})
	}
}

// A real loopback server is refused by the production policy.
func TestFetch_RefusesLoopbackServer(t *testing.T) {
	t.Setenv("LIZ_IMAGE_FETCH_ALLOW_PRIVATE", "")
	hit := false
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		hit = true
		_, _ = w.Write([]byte("png"))
	}))
	defer srv.Close()

	for _, target := range []string{srv.URL, strings.Replace(srv.URL, "127.0.0.1", "localhost", 1)} {
		_, err := Fetch(context.Background(), target)
		require.Error(t, err)
		assert.Contains(t, err.Error(), "private or internal")
	}
	assert.False(t, hit, "the server must never be contacted")
}

func TestFetch_AllowPrivateEnvTurnsGuardOff(t *testing.T) {
	t.Setenv("LIZ_IMAGE_FETCH_ALLOW_PRIVATE", "1")
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("pixels"))
	}))
	defer srv.Close()
	body, err := Fetch(context.Background(), srv.URL)
	require.NoError(t, err)
	assert.Equal(t, "pixels", string(body))
}

func TestFetch_RefusesOtherSchemes(t *testing.T) {
	for _, u := range []string{"file:///etc/passwd", "ftp://example.com/a.png", "gopher://example.com/", "data:image/png;base64,AAAA", "not a url"} {
		_, err := Fetch(context.Background(), u)
		require.Error(t, err, u)
	}
}

// allowPort permits only the one loopback port, like a public server would be
// permitted while everything else stays refused.
func allowPort(port string) func(netip.AddrPort) bool {
	return func(a netip.AddrPort) bool { return strconv.Itoa(int(a.Port())) == port }
}

func portOf(t *testing.T, raw string) string {
	t.Helper()
	u, err := url.Parse(raw)
	require.NoError(t, err)
	return u.Port()
}

func TestFetch_RedirectToRefusedAddress(t *testing.T) {
	private := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		t.Error("the redirect target must never be contacted")
	}))
	defer private.Close()
	public := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, private.URL, http.StatusFound)
	}))
	defer public.Close()

	_, err := fetchWith(context.Background(), public.URL, allowPort(portOf(t, public.URL)))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "private or internal")
}

func TestFetch_RedirectToFileSchemeRefused(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "file:///etc/passwd", http.StatusFound)
	}))
	defer srv.Close()
	_, err := fetchWith(context.Background(), srv.URL, allowPort(portOf(t, srv.URL)))
	require.Error(t, err)
}

// chain serves /0 -> /1 -> ... -> /n, where /n answers "ok".
func chain(n int) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		i, _ := strconv.Atoi(strings.TrimPrefix(r.URL.Path, "/"))
		if i >= n {
			_, _ = w.Write([]byte("ok"))
			return
		}
		http.Redirect(w, r, "/"+strconv.Itoa(i+1), http.StatusFound)
	}))
}

func TestFetch_FollowsUpToThreeRedirects(t *testing.T) {
	srv := chain(3)
	defer srv.Close()
	body, err := fetchWith(context.Background(), srv.URL+"/0", allowPort(portOf(t, srv.URL)))
	require.NoError(t, err)
	assert.Equal(t, "ok", string(body))

	srv4 := chain(4)
	defer srv4.Close()
	_, err = fetchWith(context.Background(), srv4.URL+"/0", allowPort(portOf(t, srv4.URL)))
	require.Error(t, err)
}

func TestFetch_OversizeBodyRefused(t *testing.T) {
	big := make([]byte, MaxBytes+1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) }))
	defer srv.Close()
	_, err := fetchWith(context.Background(), srv.URL, allowPort(portOf(t, srv.URL)))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "10 MB")

	exact := make([]byte, MaxBytes)
	srv2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(exact) }))
	defer srv2.Close()
	body, err := fetchWith(context.Background(), srv2.URL, allowPort(portOf(t, srv2.URL)))
	require.NoError(t, err)
	assert.Len(t, body, MaxBytes)
}

func TestFetch_Non2xxRefused(t *testing.T) {
	srv := httptest.NewServer(http.NotFoundHandler())
	defer srv.Close()
	_, err := fetchWith(context.Background(), srv.URL, allowPort(portOf(t, srv.URL)))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "404")
}
