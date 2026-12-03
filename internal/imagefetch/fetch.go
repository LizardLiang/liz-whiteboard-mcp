// Package imagefetch downloads an image for add_canvas_image behind an SSRF
// guard. The URL comes from an AI agent, so it may name an address inside the
// host's own network (the cloud metadata endpoint, a LAN service, the app's
// own container). The guard runs at DIAL time, on the address DNS actually
// returned, so a name that resolves to a private address cannot get past a
// check made on the string.
//
// Env var: LIZ_IMAGE_FETCH_ALLOW_PRIVATE=1 turns the private-range block off.
// Only docker-compose.e2e.yml sets it, so the e2e stack can fetch from a
// fixture server on its own network.
package imagefetch

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"syscall"
	"time"

	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

const (
	// MaxBytes is the largest image the app accepts (10 MiB).
	MaxBytes = 10 << 20
	// maxRedirects is how many redirects one fetch follows.
	maxRedirects = 3
	// fetchTimeout bounds the whole fetch: connect, redirects and body.
	fetchTimeout = 20 * time.Second
)

var errBlockedAddress = errors.New("blocked address")

// blockedPrefixes are ranges the netip helpers do not already cover.
var blockedPrefixes = func() []netip.Prefix {
	var out []netip.Prefix
	for _, p := range []string{
		"0.0.0.0/8",     // "this network"
		"100.64.0.0/10", // carrier-grade NAT
		"192.0.0.0/24",  // IETF protocol assignments
		"198.18.0.0/15", // benchmarking
		"240.0.0.0/4",   // reserved
		"64:ff9b::/96",  // NAT64: embeds an IPv4 address
		"fc00::/7",      // unique local
		"fe80::/10",     // link-local
	} {
		out = append(out, netip.MustParsePrefix(p))
	}
	return out
}()

// Blocked reports whether the address is one an agent must not make this
// server connect to. An IPv4-mapped IPv6 address is judged as the IPv4 address.
func Blocked(addr netip.Addr) bool {
	addr = addr.Unmap()
	if !addr.IsValid() || addr.IsUnspecified() || addr.IsLoopback() || addr.IsPrivate() ||
		addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() ||
		addr.IsInterfaceLocalMulticast() || addr.IsMulticast() {
		return true
	}
	for _, p := range blockedPrefixes {
		if p.Contains(addr) {
			return true
		}
	}
	return false
}

func allowPrivate() bool { return os.Getenv("LIZ_IMAGE_FETCH_ALLOW_PRIVATE") == "1" }

// Fetch downloads rawURL and returns its bytes. It does not trust the response
// Content-Type: the app sniffs the type and re-encodes the pixels itself.
func Fetch(ctx context.Context, rawURL string) ([]byte, error) {
	private := allowPrivate()
	return fetchWith(ctx, rawURL, func(a netip.AddrPort) bool {
		return private || !Blocked(a.Addr())
	})
}

// fetchWith is Fetch with the dial-time policy injected, for tests.
func fetchWith(ctx context.Context, rawURL string, allow func(netip.AddrPort) bool) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, fetchTimeout)
	defer cancel()

	dialer := &net.Dialer{
		Timeout: 10 * time.Second,
		Control: func(_, address string, _ syscall.RawConn) error {
			ap, err := netip.ParseAddrPort(address)
			if err != nil || !allow(ap) {
				return errBlockedAddress
			}
			return nil
		},
	}
	client := &http.Client{
		Transport: &http.Transport{
			Proxy:               nil, // a proxy would dial the proxy, not the target
			DialContext:         dialer.DialContext,
			TLSHandshakeTimeout: 10 * time.Second,
			DisableKeepAlives:   true,
		},
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) > maxRedirects {
				return errors.New("too many redirects")
			}
			return checkScheme(req.URL.Scheme)
		},
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, mcperr.NewField(mcperr.ValidationError, "url is not a valid URL.", "url")
	}
	if err := checkScheme(req.URL.Scheme); err != nil {
		return nil, mcperr.NewField(mcperr.ValidationError, "url must start with http:// or https://.", "url")
	}
	req.Header.Set("Accept", "image/png,image/jpeg,image/webp,image/gif,*/*;q=0.1")

	resp, err := client.Do(req)
	if err != nil {
		if errors.Is(err, errBlockedAddress) {
			return nil, mcperr.NewField(mcperr.ValidationError,
				"url points to a private or internal address, which this server will not fetch.", "url")
		}
		return nil, mcperr.NewField(mcperr.ValidationError,
			"Could not download the image from url (unreachable, too many redirects, or timed out).", "url")
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return nil, mcperr.NewField(mcperr.ValidationError,
			fmt.Sprintf("The image URL answered HTTP %d.", resp.StatusCode), "url")
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, MaxBytes+1))
	if err != nil {
		return nil, mcperr.NewField(mcperr.ValidationError,
			"Could not finish downloading the image from url.", "url")
	}
	if len(body) > MaxBytes {
		return nil, mcperr.NewField(mcperr.ValidationError, "The image is larger than 10 MB.", "url")
	}
	return body, nil
}

func checkScheme(scheme string) error {
	if scheme != "http" && scheme != "https" {
		return errors.New("scheme not allowed")
	}
	return nil
}
