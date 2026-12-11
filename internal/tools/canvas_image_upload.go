// create_canvas_image_upload: the first step of adding a local image file to a
// canvas board without passing its bytes through the model.
//
// Flow: this tool returns a one-time uploadUrl; the client sends the file with
// an HTTP PUT (curl -T file <uploadUrl>); add_canvas_image then takes the bytes
// by uploadId. The EDITOR gate runs here, so a caller without edit rights gets
// no URL, and runs again in add_canvas_image.
package tools

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/uploadstore"
)

var (
	uploadBaseMu  sync.RWMutex
	uploadBaseURL string
)

// UploadsRoutePrefix is the path the server mounts the upload handler on. The
// upload URL is the public origin + this prefix + the id, whatever path the
// resource URI carries.
const UploadsRoutePrefix = "/mcp/uploads/"

// SetUploadBaseURL sets the public origin of the upload route from the
// canonical MCP resource URI (MCP_RESOURCE_URI, e.g. https://host/mcp): only its
// scheme and host are kept. A value with no scheme or host leaves the origin
// empty, and create_canvas_image_upload then reports the missing address.
func SetUploadBaseURL(resourceURI string) {
	uploadBaseMu.Lock()
	defer uploadBaseMu.Unlock()
	uploadBaseURL = ""
	if u, err := url.Parse(strings.TrimSpace(resourceURI)); err == nil && u.Scheme != "" && u.Host != "" {
		uploadBaseURL = u.Scheme + "://" + u.Host
	}
}

func currentUploadBaseURL() string {
	uploadBaseMu.RLock()
	defer uploadBaseMu.RUnlock()
	return uploadBaseURL
}

type createCanvasImageUploadInput struct {
	CanvasBoardID string `json:"canvasBoardId"`
}

type canvasImageUploadResult struct {
	UploadID  string `json:"uploadId"`
	UploadURL string `json:"uploadUrl"`
	ExpiresAt string `json:"expiresAt"`
}

// canvasImageUploadFns is the injectable side of create_canvas_image_upload.
type canvasImageUploadFns struct {
	authorize func(ctx context.Context, canvasBoardID string) (string, error)
	create    func(userID, boardID string) (string, time.Time, error)
	baseURL   func() string
}

func prodCanvasImageUploadFns() canvasImageUploadFns {
	return canvasImageUploadFns{
		authorize: authorizeCanvasEdit,
		create:    uploadstore.Default.Create,
		baseURL:   currentUploadBaseURL,
	}
}

// uploadCreateError maps a store refusal at create time to a tool error.
func uploadCreateError(err error) (*mcp.CallToolResult, any, error) {
	if errors.Is(err, uploadstore.ErrFull) {
		return validationError(fmt.Sprintf(
			"Too many uploads are waiting. Finish them, or wait: an upload that has no file expires after %s, one that has a file after %s. Then retry.",
			minutesText(uploadstore.PendingTTL), minutesText(uploadstore.TTL)), "canvasBoardId")
	}
	return fail(err)
}

// minutesText writes d as a count of minutes, for example "2 minutes".
func minutesText(d time.Duration) string {
	n := int(d / time.Minute)
	if n == 1 {
		return "1 minute"
	}
	return fmt.Sprintf("%d minutes", n)
}

func createCanvasImageUpload(ctx context.Context, fns canvasImageUploadFns, in createCanvasImageUploadInput) (*mcp.CallToolResult, any, error) {
	userID, err := fns.authorize(ctx, in.CanvasBoardID)
	if err != nil {
		return fail(err)
	}
	base := fns.baseURL()
	if base == "" {
		return mcpError(mcperr.InternalError, "The server has no public upload address configured.")
	}
	id, expires, err := fns.create(userID, in.CanvasBoardID)
	if err != nil {
		return uploadCreateError(err)
	}
	return success(canvasImageUploadResult{
		UploadID:  id,
		UploadURL: base + UploadsRoutePrefix + id,
		ExpiresAt: expires.UTC().Format(time.RFC3339),
	})
}

// RegisterCanvasImageUploadTools registers create_canvas_image_upload.
func RegisterCanvasImageUploadTools(s *mcp.Server) {
	mcp.AddTool(s, &mcp.Tool{
		Name:        "create_canvas_image_upload",
		Description: "Start a local-file image upload for a canvas board: returns uploadId and a one-time uploadUrl to PUT the file to, then pass uploadId to add_canvas_image. Guide: get_tool_guide.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in createCanvasImageUploadInput) (*mcp.CallToolResult, any, error) {
		return createCanvasImageUpload(ctx, prodCanvasImageUploadFns(), in)
	})
}
