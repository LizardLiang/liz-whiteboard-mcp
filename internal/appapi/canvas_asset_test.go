package appapi

import (
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

func serveAssetAPI(t *testing.T, h http.HandlerFunc) {
	t.Helper()
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	t.Setenv("LIZ_CANVAS_ASSET_API_URL", srv.URL+"/api/canvas-assets")
	prev := assetClient
	assetClient = srv.Client()
	t.Cleanup(func() { assetClient = prev })
}

func TestUploadCanvasAsset_SendsBearerMultipartAndParsesReply(t *testing.T) {
	withStubbedToken(t, "jwt-1")
	serveAssetAPI(t, func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, "Bearer jwt-1", r.Header.Get("Authorization"))
		assert.Equal(t, testBoardID, r.URL.Query().Get("boardId"))
		require.NoError(t, r.ParseMultipartForm(1<<20))
		f, hdr, err := r.FormFile("file")
		require.NoError(t, err)
		b, _ := io.ReadAll(f)
		assert.Equal(t, "PIXELS", string(b))
		assert.Equal(t, "cat.png", hdr.Filename)
		_, _ = w.Write([]byte(`{"assetId":"a1","mime":"image/png","byteSize":6,"width":40,"height":20}`))
	})
	asset, err := UploadCanvasAsset(t.Context(), "u1", testBoardID, []byte("PIXELS"), "cat.png")
	require.NoError(t, err)
	assert.Equal(t, CanvasAsset{AssetID: "a1", Mime: "image/png", ByteSize: 6, Width: 40, Height: 20}, *asset)
}

func TestUploadCanvasAsset_MapsStatuses(t *testing.T) {
	withStubbedToken(t, "jwt-1")
	cases := []struct {
		status int
		body   string
		code   mcperr.Code
		msg    string
	}{
		{413, `{"error":"TOO_LARGE","message":"Images must be 10 MB or smaller."}`, mcperr.ValidationError, "10 MB or smaller"},
		{415, `{"error":"UNSUPPORTED_TYPE","message":"The file is not a valid image."}`, mcperr.ValidationError, "not a valid image"},
		{429, `{"error":"RATE_LIMITED","message":"Too many uploads."}`, mcperr.ConnectionError, "Too many uploads"},
		{404, `{"error":"NOT_FOUND","message":"Not found."}`, mcperr.NotFound, "EDITOR"},
		{401, `{"error":"invalid_token"}`, mcperr.SessionExpired, "credential"},
		{503, `{"error":"SERVICE_UNAVAILABLE"}`, mcperr.ConnectionError, "HTTP 503"},
	}
	for _, c := range cases {
		serveAssetAPI(t, func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(c.status)
			_, _ = w.Write([]byte(c.body))
		})
		_, err := UploadCanvasAsset(t.Context(), "u1", testBoardID, []byte("x"), "")
		var me *mcperr.McpError
		require.ErrorAs(t, err, &me, c.status)
		assert.Equal(t, c.code, me.Code, c.status)
		assert.Contains(t, me.Message, c.msg, c.status)
	}
}

func TestUploadCanvasAsset_UnreadableReply(t *testing.T) {
	withStubbedToken(t, "jwt-1")
	serveAssetAPI(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte(`{"assetId":"a1"}`)) })
	_, err := UploadCanvasAsset(t.Context(), "u1", testBoardID, []byte("x"), "")
	require.Error(t, err)
}

func TestUploadCanvasAsset_UsesALongerTimeoutThanTheSharedClient(t *testing.T) {
	assert.Greater(t, assetClient.Timeout, client.Timeout)
}
