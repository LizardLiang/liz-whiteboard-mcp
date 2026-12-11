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

// SetUploadBaseURL sets the public base of the upload route. Pass the
// canonical MCP resource URI (MCP_RESOURCE_URI, e.g. https://host/mcp): the
// upload URL is that value + "/uploads/" + id.
func SetUploadBaseURL(resourceURI string) {
	uploadBaseMu.Lock()
	defer uploadBaseMu.Unlock()
	uploadBaseURL = strings.TrimRight(strings.TrimSpace(resourceURI), "/")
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
		if errors.Is(err, uploadstore.ErrFull) {
			return mcpError(mcperr.ValidationError,
				"Too many uploads are waiting. Finish or wait out the pending ones (10 minutes), then retry.")
		}
		return fail(err)
	}
	return success(canvasImageUploadResult{
		UploadID:  id,
		UploadURL: base + "/uploads/" + id,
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
