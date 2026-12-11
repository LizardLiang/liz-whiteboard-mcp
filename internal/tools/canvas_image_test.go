package tools

import (
	"context"
	"encoding/base64"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/appapi"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/data"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/socket"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/uploadstore"
)

type fakeImageEnv struct {
	asset    appapi.CanvasAsset
	uploaded [][]byte
	names    []string
	fetched  []string
	events   []string
	payloads []map[string]any
	order    []string
	authFail error
	fetchErr error
	upErr    error
	emitErr  error
}

func (f *fakeImageEnv) fns() canvasImageFns {
	return canvasImageFns{
		canvasTableFns: canvasTableFns{
			authorize: func(context.Context, string) (string, error) {
				f.order = append(f.order, "authorize")
				return "user-1", f.authFail
			},
			loadElement: func(context.Context, string) (*data.CanvasElement, error) { return nil, nil },
			emit: func(_ context.Context, _, _, event string, p map[string]any) (socket.AckResult, error) {
				f.order = append(f.order, "emit")
				f.events = append(f.events, event)
				f.payloads = append(f.payloads, p)
				if f.emitErr != nil {
					return nil, f.emitErr
				}
				return socket.AckResult{"ok": true, "entity": map[string]any{"id": "el-1"}}, nil
			},
		},
		fetch: func(_ context.Context, u string) ([]byte, error) {
			f.order = append(f.order, "fetch")
			f.fetched = append(f.fetched, u)
			return []byte("FETCHED"), f.fetchErr
		},
		upload: func(_ context.Context, _, _ string, b []byte, name string) (*appapi.CanvasAsset, error) {
			f.order = append(f.order, "upload")
			f.uploaded = append(f.uploaded, b)
			f.names = append(f.names, name)
			if f.upErr != nil {
				return nil, f.upErr
			}
			a := f.asset
			return &a, nil
		},
	}
}

func newImageEnv(w, h int) *fakeImageEnv {
	return &fakeImageEnv{asset: appapi.CanvasAsset{AssetID: "11111111-2222-4333-8444-555555555555", Width: w, Height: h}}
}

func b64(s string) *string { return sp(base64.StdEncoding.EncodeToString([]byte(s))) }

func TestAddCanvasImage_NaturalSizeUnder800(t *testing.T) {
	env := newImageEnv(400, 100)
	res, _, _ := addCanvasImage(t.Context(), env.fns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, Base64: b64("PX")})
	require.False(t, res.IsError, textOf(res))
	p := env.payloads[0]
	assert.Equal(t, "image", p["kind"])
	assert.Equal(t, 400.0, p["width"])
	assert.Equal(t, 100.0, p["height"])
	assert.Equal(t, 0.0, p["positionX"])
	assert.Equal(t, map[string]any{"kind": "image", "assetId": env.asset.AssetID, "naturalWidth": 400, "naturalHeight": 100}, p["props"])
	assert.Equal(t, []string{"element:create"}, env.events)
	assert.Equal(t, []byte("PX"), env.uploaded[0])
}

func TestAddCanvasImage_Caps800LongestSide(t *testing.T) {
	env := newImageEnv(1600, 400)
	res, _, _ := addCanvasImage(t.Context(), env.fns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, Base64: b64("PX")})
	require.False(t, res.IsError, textOf(res))
	assert.Equal(t, 800.0, env.payloads[0]["width"])
	assert.Equal(t, 200.0, env.payloads[0]["height"])

	tall := newImageEnv(300, 2400)
	res, _, _ = addCanvasImage(t.Context(), tall.fns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, Base64: b64("PX")})
	require.False(t, res.IsError)
	assert.Equal(t, 100.0, tall.payloads[0]["width"])
	assert.Equal(t, 800.0, tall.payloads[0]["height"])
}

func TestAddCanvasImage_WidthOnlyKeepsAspect(t *testing.T) {
	env := newImageEnv(400, 100)
	in := addCanvasImageInput{CanvasBoardID: canvasTestBoardID, Base64: b64("PX"), Width: f64Ptr(1000), PositionX: 5, PositionY: -7}
	res, _, _ := addCanvasImage(t.Context(), env.fns(), in)
	require.False(t, res.IsError, textOf(res))
	assert.Equal(t, 1000.0, env.payloads[0]["width"])
	assert.Equal(t, 250.0, env.payloads[0]["height"])
	assert.Equal(t, 5.0, env.payloads[0]["positionX"])
	assert.Equal(t, -7.0, env.payloads[0]["positionY"])
}

func TestAddCanvasImage_ExactlyOneSource(t *testing.T) {
	for name, in := range map[string]addCanvasImageInput{
		"both":    {CanvasBoardID: canvasTestBoardID, URL: sp("https://x.test/a.png"), Base64: b64("PX")},
		"neither": {CanvasBoardID: canvasTestBoardID},
		"blank":   {CanvasBoardID: canvasTestBoardID, URL: sp("  ")},
	} {
		env := newImageEnv(10, 10)
		res, _, _ := addCanvasImage(t.Context(), env.fns(), in)
		require.True(t, res.IsError, name)
		assert.Contains(t, textOf(res), "exactly one of url, base64 or uploadId", name)
		assert.Empty(t, env.order, name)
	}
}

func TestAddCanvasImage_URLGatesBeforeFetch(t *testing.T) {
	env := newImageEnv(10, 10)
	env.authFail = errors.New("denied")
	res, _, _ := addCanvasImage(t.Context(), env.fns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, URL: sp("https://x.test/a.png")})
	require.True(t, res.IsError)
	assert.Equal(t, []string{"authorize"}, env.order, "a caller without edit rights must not trigger a fetch")

	ok := newImageEnv(10, 10)
	res, _, _ = addCanvasImage(t.Context(), ok.fns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, URL: sp(" https://x.test/a.png "), Filename: sp("a.png")})
	require.False(t, res.IsError, textOf(res))
	assert.Equal(t, []string{"authorize", "fetch", "upload", "emit"}, ok.order)
	assert.Equal(t, []string{"https://x.test/a.png"}, ok.fetched)
	assert.Equal(t, []byte("FETCHED"), ok.uploaded[0])
	assert.Equal(t, []string{"a.png"}, ok.names)
}

func TestAddCanvasImage_NoElementWhenUploadRefused(t *testing.T) {
	env := newImageEnv(10, 10)
	env.upErr = errors.New("415")
	res, _, _ := addCanvasImage(t.Context(), env.fns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, Base64: b64("not an image")})
	require.True(t, res.IsError)
	assert.Empty(t, env.events)
}

func TestAddCanvasImage_RefusesOversideImage(t *testing.T) {
	env := newImageEnv(25000, 100)
	res, _, _ := addCanvasImage(t.Context(), env.fns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, Base64: b64("PX")})
	require.True(t, res.IsError)
	assert.Contains(t, textOf(res), "20000")
	assert.Empty(t, env.events)
}

func TestAddCanvasImage_ValidatesNumbers(t *testing.T) {
	env := newImageEnv(10, 10)
	for name, in := range map[string]addCanvasImageInput{
		"zero width": {CanvasBoardID: canvasTestBoardID, Base64: b64("PX"), Width: f64Ptr(0)},
		"huge x":     {CanvasBoardID: canvasTestBoardID, Base64: b64("PX"), PositionX: 1e9},
		"long name":  {CanvasBoardID: canvasTestBoardID, Base64: b64("PX"), Filename: sp(strings.Repeat("a", 300))},
	} {
		res, _, _ := addCanvasImage(t.Context(), env.fns(), in)
		assert.True(t, res.IsError, name)
	}
	assert.Empty(t, env.order)
}

func TestDecodeImageBase64(t *testing.T) {
	raw := base64.StdEncoding.EncodeToString([]byte("hello"))

	got, e := decodeImageBase64(raw)
	require.Nil(t, e)
	assert.Equal(t, "hello", string(got))

	got, e = decodeImageBase64("data:image/png;base64," + raw)
	require.Nil(t, e)
	assert.Equal(t, "hello", string(got))

	got, e = decodeImageBase64("aGVs\nbG8=")
	require.Nil(t, e)
	assert.Equal(t, "hello", string(got))

	_, e = decodeImageBase64("data:image/png,rawtext")
	require.NotNil(t, e)
	_, e = decodeImageBase64("%%%not base64%%%")
	require.NotNil(t, e)
}

func TestDecodeImageBase64_SizeCap(t *testing.T) {
	atCap := base64.StdEncoding.EncodeToString(make([]byte, canvasImageMaxBytes))
	got, e := decodeImageBase64(atCap)
	require.Nil(t, e)
	assert.Len(t, got, canvasImageMaxBytes)

	over := base64.StdEncoding.EncodeToString(make([]byte, canvasImageMaxBytes+1))
	_, e = decodeImageBase64(over)
	require.NotNil(t, e)
	assert.Contains(t, e.Message, "10 MB")

	_, e = decodeImageBase64("data:image/png;base64," + over)
	require.NotNil(t, e)
}

func TestCanvasImageSize(t *testing.T) {
	w, h := canvasImageSize(800, 600, nil)
	assert.Equal(t, [2]float64{800, 600}, [2]float64{w, h})
	w, h = canvasImageSize(801, 801, nil)
	assert.InDelta(t, 800, w, 1e-9)
	assert.InDelta(t, 800, h, 1e-9)
	w, h = canvasImageSize(200, 100, f64Ptr(50))
	assert.Equal(t, [2]float64{50, 25}, [2]float64{w, h})
}

// uploadEnv wires an upload store (with a movable clock) into the image fns.
type uploadEnv struct {
	*fakeImageEnv
	store *uploadstore.Store
	now   time.Time
}

func newUploadEnv() *uploadEnv {
	e := &uploadEnv{fakeImageEnv: newImageEnv(40, 20), now: time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)}
	e.store = uploadstore.NewWithClock(func() time.Time { return e.now })
	return e
}

func (e *uploadEnv) uploadFns() canvasImageFns {
	f := e.fns()
	f.takeUpload = e.store.Take
	return f
}

// put creates an entry for user-1 on the test board and PUTs data to it.
func (e *uploadEnv) put(t *testing.T, userID, boardID string, data []byte) string {
	t.Helper()
	id, _, err := e.store.Create(userID, boardID)
	require.NoError(t, err)
	require.NoError(t, e.store.BeginPut(id))
	require.NoError(t, e.store.FinishPut(id, data))
	return id
}

func TestAddCanvasImage_UploadIDHappyPath(t *testing.T) {
	env := newUploadEnv()
	id := env.put(t, "user-1", canvasTestBoardID, []byte("PUT-BYTES"))

	res, _, _ := addCanvasImage(t.Context(), env.uploadFns(), addCanvasImageInput{
		CanvasBoardID: canvasTestBoardID, UploadID: sp(id), Filename: sp("shot.webp"), PositionX: 3,
	})
	require.False(t, res.IsError, textOf(res))
	assert.Equal(t, []string{"authorize", "upload", "emit"}, env.order, "no fetch; the gate runs first")
	assert.Equal(t, []byte("PUT-BYTES"), env.uploaded[0])
	assert.Equal(t, []string{"shot.webp"}, env.names)
	assert.Equal(t, 40.0, env.payloads[0]["width"])

	res, _, _ = addCanvasImage(t.Context(), env.uploadFns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, UploadID: sp(id)})
	require.True(t, res.IsError, "an uploadId works once")
	assert.Len(t, env.uploaded, 1)
}

func TestAddCanvasImage_UploadIDGateBeforeTake(t *testing.T) {
	env := newUploadEnv()
	id := env.put(t, "user-1", canvasTestBoardID, []byte("x"))
	env.authFail = errors.New("denied")

	res, _, _ := addCanvasImage(t.Context(), env.uploadFns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, UploadID: sp(id)})
	require.True(t, res.IsError)
	assert.Equal(t, []string{"authorize"}, env.order)

	env.authFail = nil
	res, _, _ = addCanvasImage(t.Context(), env.uploadFns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, UploadID: sp(id)})
	assert.False(t, res.IsError, "a denied caller did not consume the entry: "+textOf(res))
}

func TestAddCanvasImage_UploadIDMismatchDoesNotConsume(t *testing.T) {
	env := newUploadEnv()
	const otherBoard = "99999999-9999-4999-8999-999999999999"
	forOtherUser := env.put(t, "someone-else", canvasTestBoardID, []byte("x"))
	forOtherBoard := env.put(t, "user-1", otherBoard, []byte("y"))

	for name, id := range map[string]string{"other user": forOtherUser, "other board": forOtherBoard} {
		res, _, _ := addCanvasImage(t.Context(), env.uploadFns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, UploadID: sp(id)})
		require.True(t, res.IsError, name)
		assert.Contains(t, textOf(res), "unknown, expired, already used, or belongs to another board", name)
	}
	assert.Empty(t, env.uploaded)
	assert.Equal(t, 2, env.store.Len(), "a mismatch must not consume either entry")

	_, err := env.store.Take(forOtherBoard, "user-1", otherBoard)
	assert.NoError(t, err, "the real owner can still take it")
}

func TestAddCanvasImage_UploadIDExpiredMissingAndNotYetPut(t *testing.T) {
	env := newUploadEnv()
	expired := env.put(t, "user-1", canvasTestBoardID, []byte("x"))
	pending, _, _ := env.store.Create("user-1", canvasTestBoardID)

	res, _, _ := addCanvasImage(t.Context(), env.uploadFns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, UploadID: sp(pending)})
	require.True(t, res.IsError)
	assert.Contains(t, textOf(res), "PUT the file to the uploadUrl first")

	env.now = env.now.Add(uploadstore.TTL + uploadstore.PendingTTL)
	for name, id := range map[string]string{"expired": expired, "missing": "no-such-id"} {
		res, _, _ := addCanvasImage(t.Context(), env.uploadFns(), addCanvasImageInput{CanvasBoardID: canvasTestBoardID, UploadID: sp(id)})
		require.True(t, res.IsError, name)
		assert.Contains(t, textOf(res), "unknown, expired", name)
	}
	assert.Empty(t, env.uploaded)
	assert.NotContains(t, env.order, "emit")
}

func TestAddCanvasImage_UploadIDCountsAsASource(t *testing.T) {
	env := newUploadEnv()
	res, _, _ := addCanvasImage(t.Context(), env.uploadFns(), addCanvasImageInput{
		CanvasBoardID: canvasTestBoardID, UploadID: sp("abc"), URL: sp("https://x.test/a.png"),
	})
	require.True(t, res.IsError)
	assert.Contains(t, textOf(res), "exactly one of url, base64 or uploadId")
	assert.Empty(t, env.order)
}

func TestCreateCanvasImageUpload(t *testing.T) {
	store := uploadstore.New()
	var order []string
	fns := canvasImageUploadFns{
		authorize: func(context.Context, string) (string, error) {
			order = append(order, "authorize")
			return "user-1", nil
		},
		create: func(u, b string) (string, time.Time, error) {
			order = append(order, "create")
			return store.Create(u, b)
		},
		baseURL: func() string { return "https://mcp.example.test" },
	}
	res, _, _ := createCanvasImageUpload(t.Context(), fns, createCanvasImageUploadInput{CanvasBoardID: canvasTestBoardID})
	require.False(t, res.IsError, textOf(res))
	assert.Equal(t, []string{"authorize", "create"}, order)
	body := textOf(res)
	assert.Contains(t, body, `"uploadUrl":"https://mcp.example.test/mcp/uploads/`)
	assert.Contains(t, body, `"uploadId":`)
	assert.Contains(t, body, `"expiresAt":`)
	assert.Equal(t, 1, store.Len())
}

func TestCreateCanvasImageUpload_DeniedCreatesNothing(t *testing.T) {
	store := uploadstore.New()
	fns := canvasImageUploadFns{
		authorize: func(context.Context, string) (string, error) { return "", errors.New("denied") },
		create:    store.Create,
		baseURL:   func() string { return "https://h/mcp" },
	}
	res, _, _ := createCanvasImageUpload(t.Context(), fns, createCanvasImageUploadInput{CanvasBoardID: canvasTestBoardID})
	require.True(t, res.IsError)
	assert.Zero(t, store.Len())
}

func TestCreateCanvasImageUpload_FullStoreAndNoBase(t *testing.T) {
	store := uploadstore.New()
	for i := 0; i < uploadstore.MaxPerUser; i++ {
		_, _, err := store.Create("user-1", canvasTestBoardID)
		require.NoError(t, err)
	}
	fns := canvasImageUploadFns{
		authorize: func(context.Context, string) (string, error) { return "user-1", nil },
		create:    store.Create,
		baseURL:   func() string { return "https://h/mcp" },
	}
	res, _, _ := createCanvasImageUpload(t.Context(), fns, createCanvasImageUploadInput{CanvasBoardID: canvasTestBoardID})
	require.True(t, res.IsError)
	assert.Contains(t, textOf(res), "Too many uploads")

	fns.baseURL = func() string { return "" }
	res, _, _ = createCanvasImageUpload(t.Context(), fns, createCanvasImageUploadInput{CanvasBoardID: canvasTestBoardID})
	require.True(t, res.IsError)
	assert.Equal(t, 8, store.Len(), "no entry is created without a public base")
}

func TestSetUploadBaseURL_KeepsSchemeAndHostOnly(t *testing.T) {
	t.Cleanup(func() { SetUploadBaseURL("") })
	SetUploadBaseURL(" https://h/mcp/ ")
	assert.Equal(t, "https://h", currentUploadBaseURL())
	SetUploadBaseURL("http://localhost:8080/some/other/path")
	assert.Equal(t, "http://localhost:8080", currentUploadBaseURL())
	SetUploadBaseURL("not a url")
	assert.Empty(t, currentUploadBaseURL())
}

func TestAddCanvasImage_UploadIDFailureAfterTakeSaysUploadWasUsed(t *testing.T) {
	const note = "This upload was used; call create_canvas_image_upload and PUT the file again."
	run := func(t *testing.T, env *uploadEnv, src addCanvasImageInput) *mcp.CallToolResult {
		t.Helper()
		src.CanvasBoardID = canvasTestBoardID
		res, _, _ := addCanvasImage(t.Context(), env.uploadFns(), src)
		require.True(t, res.IsError)
		return res
	}
	t.Run("app upload error", func(t *testing.T) {
		env := newUploadEnv()
		env.upErr = errors.New("415")
		id := env.put(t, "user-1", canvasTestBoardID, []byte("x"))
		assert.Contains(t, textOf(run(t, env, addCanvasImageInput{UploadID: sp(id)})), note)
	})
	t.Run("pixel size", func(t *testing.T) {
		env := newUploadEnv()
		env.asset.Width = 25000
		id := env.put(t, "user-1", canvasTestBoardID, []byte("x"))
		assert.Contains(t, textOf(run(t, env, addCanvasImageInput{UploadID: sp(id)})), note)
	})
	t.Run("emit", func(t *testing.T) {
		env := newUploadEnv()
		env.emitErr = errors.New("socket down")
		id := env.put(t, "user-1", canvasTestBoardID, []byte("x"))
		assert.Contains(t, textOf(run(t, env, addCanvasImageInput{UploadID: sp(id)})), note)
	})
	t.Run("take error stays ambiguous and other sources get no note", func(t *testing.T) {
		env := newUploadEnv()
		assert.NotContains(t, textOf(run(t, env, addCanvasImageInput{UploadID: sp("nope")})), note)
		env.upErr = errors.New("415")
		assert.NotContains(t, textOf(run(t, env, addCanvasImageInput{Base64: b64("x")})), note)
	})
}
