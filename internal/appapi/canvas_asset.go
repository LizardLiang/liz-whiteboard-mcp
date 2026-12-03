package appapi

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"net/url"
	"os"
	"strings"
	"time"

	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

// defaultCanvasAssetAPIURL mirrors the other route defaults.
const defaultCanvasAssetAPIURL = "http://localhost:3000/api/canvas-assets"

// assetClient has its own, longer timeout: the shared 5 s client is sized for
// small JSON calls, and an upload of up to 10 MB is re-encoded by the app
// before it answers.
var assetClient = &http.Client{Timeout: 60 * time.Second}

// canvasAssetAPIURL resolves the route URL at call time.
func canvasAssetAPIURL() string {
	if u := os.Getenv("LIZ_CANVAS_ASSET_API_URL"); u != "" {
		return u
	}
	return defaultCanvasAssetAPIURL
}

// CanvasAsset is the app's answer to a stored upload. Width and Height are the
// natural size of the re-encoded image, which is what the element stores.
type CanvasAsset struct {
	AssetID  string `json:"assetId"`
	Mime     string `json:"mime"`
	ByteSize int    `json:"byteSize"`
	Width    int    `json:"width"`
	Height   int    `json:"height"`
}

// assetErrorBody is the app's error envelope: {error, message}.
type assetErrorBody struct {
	Message string `json:"message"`
}

// UploadCanvasAsset uploads image bytes to a canvas board and returns the stored
// asset. The app sniffs the type from the bytes, re-encodes the image so only
// pixels survive, and checks the caller has EDITOR on the board's project.
//
// The credential is the collab-audience JWT, never the client's own MCP token.
func UploadCanvasAsset(ctx context.Context, userID, boardID string, data []byte, filename string) (*CanvasAsset, error) {
	token, err := getToken(ctx, userID)
	if err != nil {
		return nil, mcperr.New(mcperr.ConnectionError,
			"Could not obtain a collaboration credential from the liz-whiteboard app. "+
				"Check that the app is running and that MCP_CLIENT_SECRET matches the app's.")
	}

	if filename == "" {
		filename = "image"
	}
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	hdr := make(textproto.MIMEHeader)
	hdr.Set("Content-Disposition",
		fmt.Sprintf(`form-data; name="file"; filename="%s"`, quoteFilename(filename)))
	hdr.Set("Content-Type", "application/octet-stream")
	part, err := mw.CreatePart(hdr)
	if err != nil {
		return nil, mcperr.New(mcperr.InternalError, "Could not build the image upload.")
	}
	if _, err := part.Write(data); err != nil {
		return nil, mcperr.New(mcperr.InternalError, "Could not build the image upload.")
	}
	if err := mw.Close(); err != nil {
		return nil, mcperr.New(mcperr.InternalError, "Could not build the image upload.")
	}

	endpoint := canvasAssetAPIURL()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost,
		endpoint+"?boardId="+url.QueryEscape(boardID), &body)
	if err != nil {
		return nil, mcperr.New(mcperr.InternalError, "Could not build the image upload.")
	}
	req.Header.Set("Content-Type", mw.FormDataContentType())
	req.Header.Set("Authorization", "Bearer "+token)

	resp, err := assetClient.Do(req)
	if err != nil {
		return nil, mcperr.NewNoResponse(
			fmt.Sprintf("Cannot reach the liz-whiteboard app at %s. "+
				"Start the app, or set LIZ_CANVAS_ASSET_API_URL to its address.", endpoint))
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 64*1024))

	if resp.StatusCode != http.StatusOK {
		return nil, assetStatusError(resp.StatusCode, raw, endpoint)
	}
	var asset CanvasAsset
	if err := json.Unmarshal(raw, &asset); err != nil || asset.AssetID == "" || asset.Width <= 0 || asset.Height <= 0 {
		return nil, mcperr.New(mcperr.ConnectionError,
			fmt.Sprintf("The liz-whiteboard app at %s returned an unreadable image upload response.", endpoint))
	}
	return &asset, nil
}

// quoteFilename keeps a caller-supplied name from breaking the multipart header.
func quoteFilename(name string) string {
	return strings.NewReplacer(`"`, "", "\\", "", "\r", "", "\n", "").Replace(name)
}

// assetStatusError maps one upload status onto the MCP taxonomy. For the
// statuses the app owns the wording of (413, 415, 429) its own message is
// passed through, capped, because it tells the agent what to fix.
func assetStatusError(status int, raw []byte, endpoint string) error {
	var env assetErrorBody
	_ = json.Unmarshal(raw, &env)
	msg := env.Message
	if len(msg) > 200 {
		msg = msg[:200]
	}
	switch status {
	case http.StatusUnauthorized:
		return mcperr.New(mcperr.SessionExpired,
			"The liz-whiteboard app rejected this server's collaboration credential. "+
				"Check that MCP_CLIENT_SECRET, OAUTH_ISSUER, and COLLAB_RESOURCE_URI match the app's values.")
	case http.StatusNotFound:
		return mcperr.New(mcperr.NotFound, "Canvas board not found, or you need the EDITOR role on its project.")
	case http.StatusRequestEntityTooLarge:
		return mcperr.New(mcperr.ValidationError, orDefault(msg, "The image is too large."))
	case http.StatusUnsupportedMediaType:
		return mcperr.New(mcperr.ValidationError, orDefault(msg, "The file is not a PNG, JPEG, WebP or GIF image."))
	case http.StatusTooManyRequests:
		return mcperr.New(mcperr.ConnectionError, orDefault(msg, "Too many uploads. Try again in a minute."))
	default:
		return mcperr.New(mcperr.ConnectionError,
			fmt.Sprintf("The liz-whiteboard app at %s returned HTTP %d for an image upload.", endpoint, status))
	}
}

func orDefault(s, fallback string) string {
	if s == "" {
		return fallback
	}
	return s
}
