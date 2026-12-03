// add_canvas_image: put a PNG, JPEG, WebP or GIF on a canvas board from a URL
// or from base64 data.
//
// The tool never writes pixels itself. It gets the bytes (a guarded fetch or a
// base64 decode), uploads them through the app's POST /api/canvas-assets route,
// and that route re-encodes the image so only pixels are stored. Then the tool
// creates the element over the collaboration socket, the same path every other
// canvas write takes, so open browsers re-render live.
//
// Order matters: the EDITOR gate runs BEFORE the fetch, so a caller without
// edit rights cannot make this server fetch an arbitrary URL.
package tools

import (
	"context"
	"encoding/base64"
	"fmt"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/appapi"
	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/imagefetch"
)

const (
	// canvasImageMaxBytes mirrors the app's 10 MB upload cap.
	canvasImageMaxBytes = imagefetch.MaxBytes
	// canvasImageDefaultMaxSide is the longest side of an image placed without
	// an explicit width.
	canvasImageDefaultMaxSide = 800
	// canvasImageNaturalMax mirrors naturalWidth/naturalHeight .max(20000) in
	// the app's image props schema.
	canvasImageNaturalMax = 20000
	canvasImageNameMax    = 255
)

type addCanvasImageInput struct {
	CanvasBoardID string   `json:"canvasBoardId"`
	URL           *string  `json:"url,omitempty" jsonschema:"http(s) URL of the image. Give exactly one of url or base64"`
	Base64        *string  `json:"base64,omitempty" jsonschema:"Image bytes as base64, raw or a data:image/...;base64, URL; at most 10 MB decoded. Give exactly one of url or base64"`
	PositionX     float64  `json:"positionX,omitempty" jsonschema:"Left edge; default 0"`
	PositionY     float64  `json:"positionY,omitempty" jsonschema:"Top edge; default 0"`
	Width         *float64 `json:"width,omitempty" jsonschema:"Greater than 0, at most 100000; height follows the image aspect. Default: natural size, longest side at most 800"`
	Filename      *string  `json:"filename,omitempty" jsonschema:"Optional label for the upload"`
}

// canvasImageFns is the injectable side of add_canvas_image.
type canvasImageFns struct {
	canvasTableFns
	fetch  func(ctx context.Context, rawURL string) ([]byte, error)
	upload func(ctx context.Context, userID, boardID string, data []byte, filename string) (*appapi.CanvasAsset, error)
}

func prodCanvasImageFns() canvasImageFns {
	return canvasImageFns{
		canvasTableFns: prodCanvasTableFns(),
		fetch:          imagefetch.Fetch,
		upload:         appapi.UploadCanvasAsset,
	}
}

// decodeImageBase64 decodes raw base64 or a data:image/...;base64, URL. It
// refuses before decoding when the text alone proves the result is over the cap.
func decodeImageBase64(s string) ([]byte, *mcperr.McpError) {
	s = strings.TrimSpace(s)
	if strings.HasPrefix(s, "data:") {
		comma := strings.IndexByte(s, ',')
		if comma < 0 || !strings.Contains(strings.ToLower(s[:comma]), ";base64") {
			return nil, mcperr.NewField(mcperr.ValidationError,
				"base64 must be raw base64 or a data:image/...;base64, URL.", "base64")
		}
		s = s[comma+1:]
	}
	// Four base64 characters make three bytes. Whitespace inside the text is
	// still counted, which only makes this refusal early, never wrong.
	if len(s)/4*3 > canvasImageMaxBytes+3 {
		return nil, mcperr.NewField(mcperr.ValidationError, "The image is larger than 10 MB.", "base64")
	}
	s = strings.Map(func(r rune) rune {
		if r == '\n' || r == '\r' || r == ' ' || r == '\t' {
			return -1
		}
		return r
	}, s)
	raw, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		raw, err = base64.RawStdEncoding.DecodeString(strings.TrimRight(s, "="))
	}
	if err != nil {
		return nil, mcperr.NewField(mcperr.ValidationError, "base64 is not valid base64 data.", "base64")
	}
	if len(raw) == 0 {
		return nil, mcperr.NewField(mcperr.ValidationError, "base64 decoded to no data.", "base64")
	}
	if len(raw) > canvasImageMaxBytes {
		return nil, mcperr.NewField(mcperr.ValidationError, "The image is larger than 10 MB.", "base64")
	}
	return raw, nil
}

// canvasImageSize returns the element size for an image of natural size
// nw x nh. With no width the image keeps its natural size, scaled down so its
// longest side is at most canvasImageDefaultMaxSide. With a width the height is
// width x aspect.
func canvasImageSize(nw, nh int, width *float64) (float64, float64) {
	if width != nil {
		return *width, *width * float64(nh) / float64(nw)
	}
	w, h := float64(nw), float64(nh)
	if longest := max(w, h); longest > canvasImageDefaultMaxSide {
		scale := canvasImageDefaultMaxSide / longest
		w, h = w*scale, h*scale
	}
	return w, h
}

func addCanvasImage(ctx context.Context, fns canvasImageFns, in addCanvasImageInput) (*mcp.CallToolResult, any, error) {
	hasURL := in.URL != nil && strings.TrimSpace(*in.URL) != ""
	hasB64 := in.Base64 != nil && strings.TrimSpace(*in.Base64) != ""
	if hasURL == hasB64 {
		return validationError("Give exactly one of url or base64.", "url")
	}
	if e := checkCanvasCoord("positionX", in.PositionX); e != nil {
		return fail(e)
	}
	if e := checkCanvasCoord("positionY", in.PositionY); e != nil {
		return fail(e)
	}
	if in.Width != nil {
		if e := checkCanvasSize("width", *in.Width); e != nil {
			return fail(e)
		}
	}
	filename := ""
	if in.Filename != nil {
		if e := checkMaxLen("filename", *in.Filename, canvasImageNameMax); e != nil {
			return fail(e)
		}
		filename = *in.Filename
	}

	var data []byte
	if hasB64 {
		var e *mcperr.McpError
		if data, e = decodeImageBase64(*in.Base64); e != nil {
			return fail(e)
		}
	}

	userID, err := fns.authorize(ctx, in.CanvasBoardID)
	if err != nil {
		return fail(err)
	}

	if hasURL {
		if data, err = fns.fetch(ctx, strings.TrimSpace(*in.URL)); err != nil {
			return fail(err)
		}
	}

	asset, err := fns.upload(ctx, userID, in.CanvasBoardID, data, filename)
	if err != nil {
		return fail(err)
	}
	if asset.Width > canvasImageNaturalMax || asset.Height > canvasImageNaturalMax {
		return validationError(fmt.Sprintf(
			"The image is %dx%d px; at most %d px on a side is supported.",
			asset.Width, asset.Height, canvasImageNaturalMax), "url")
	}

	w, h := canvasImageSize(asset.Width, asset.Height, in.Width)
	if e := checkCanvasSize("width", w); e != nil {
		return fail(e)
	}
	if e := checkCanvasSize("height", h); e != nil {
		return fail(e)
	}

	payload := map[string]any{
		"kind":      "image",
		"positionX": in.PositionX,
		"positionY": in.PositionY,
		"width":     w,
		"height":    h,
		"props": map[string]any{
			"kind":          "image",
			"assetId":       asset.AssetID,
			"naturalWidth":  asset.Width,
			"naturalHeight": asset.Height,
		},
	}
	entity, res := emitCreateWithID(ctx, fns.canvasTableFns, userID, in.CanvasBoardID, payload,
		"Server rejected canvas image creation.")
	if res != nil {
		return res, nil, nil
	}
	return success(entity)
}

// RegisterCanvasImageTools registers add_canvas_image.
func RegisterCanvasImageTools(s *mcp.Server) {
	mcp.AddTool(s, &mcp.Tool{
		Name:        "add_canvas_image",
		Description: "Add a PNG, JPEG, WebP or GIF image to a canvas board from a URL or base64 data (max 10 MB). Guide: get_tool_guide.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in addCanvasImageInput) (*mcp.CallToolResult, any, error) {
		return addCanvasImage(ctx, prodCanvasImageFns(), in)
	})
}
