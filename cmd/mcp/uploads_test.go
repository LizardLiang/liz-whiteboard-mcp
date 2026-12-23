package main

import (
	"bytes"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/uploadstore"
)

func doUpload(h http.Handler, method, id string, body []byte) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, uploadsPrefix+id, bytes.NewReader(body))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestUploadHandler_PutStoresBytesForTake(t *testing.T) {
	store := uploadstore.New()
	id, _, err := store.Create("u", "b")
	require.NoError(t, err)

	rec := doUpload(uploadHandler(store), http.MethodPut, id, []byte("IMG"))
	assert.Equal(t, http.StatusNoContent, rec.Code)

	got, err := store.Take(id, "u", "b")
	require.NoError(t, err)
	assert.Equal(t, "IMG", string(got))
}

func TestUploadHandler_OnlyPut(t *testing.T) {
	store := uploadstore.New()
	id, _, _ := store.Create("u", "b")
	for _, m := range []string{http.MethodGet, http.MethodPost, http.MethodDelete, http.MethodHead} {
		rec := doUpload(uploadHandler(store), m, id, []byte("x"))
		assert.Equal(t, http.StatusMethodNotAllowed, rec.Code, m)
		assert.Equal(t, http.MethodPut, rec.Header().Get("Allow"), m)
	}
	_, err := store.Take(id, "u", "b")
	assert.ErrorIs(t, err, uploadstore.ErrNotReady, "a refused method stores nothing")
}

func TestUploadHandler_UnknownExpiredAndUsedAre404(t *testing.T) {
	now := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	store := uploadstore.NewWithClock(func() time.Time { return now })
	h := uploadHandler(store)

	assert.Equal(t, http.StatusNotFound, doUpload(h, http.MethodPut, "nope", []byte("x")).Code)
	assert.Equal(t, http.StatusNotFound, doUpload(h, http.MethodPut, "", []byte("x")).Code)
	assert.Equal(t, http.StatusNotFound, doUpload(h, http.MethodPut, "a/b", []byte("x")).Code)

	expired, _, _ := store.Create("u", "b")
	now = now.Add(uploadstore.TTL)
	assert.Equal(t, http.StatusNotFound, doUpload(h, http.MethodPut, expired, []byte("x")).Code)

	used, _, _ := store.Create("u", "b")
	require.Equal(t, http.StatusNoContent, doUpload(h, http.MethodPut, used, []byte("x")).Code)
	_, err := store.Take(used, "u", "b")
	require.NoError(t, err)
	assert.Equal(t, http.StatusNotFound, doUpload(h, http.MethodPut, used, []byte("y")).Code)
}

func TestUploadHandler_Over10MBIs413AndCanRetry(t *testing.T) {
	store := uploadstore.New()
	id, _, _ := store.Create("u", "b")
	h := uploadHandler(store)

	rec := doUpload(h, http.MethodPut, id, make([]byte, uploadstore.MaxBytes+1))
	assert.Equal(t, http.StatusRequestEntityTooLarge, rec.Code)

	// A body of unknown length (no Content-Length) is cut off at the cap too.
	req := httptest.NewRequest(http.MethodPut, uploadsPrefix+id, bytes.NewReader(make([]byte, uploadstore.MaxBytes+1)))
	req.ContentLength = -1
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	assert.Equal(t, http.StatusRequestEntityTooLarge, rec.Code)

	assert.Equal(t, http.StatusNoContent, doUpload(h, http.MethodPut, id, make([]byte, uploadstore.MaxBytes)).Code,
		"a refusal releases the entry; a file at the cap is accepted")
}

func TestUploadHandler_DoublePutIsRefusedAndKeepsFirstFile(t *testing.T) {
	store := uploadstore.New()
	id, _, _ := store.Create("u", "b")
	h := uploadHandler(store)

	require.Equal(t, http.StatusNoContent, doUpload(h, http.MethodPut, id, []byte("first")).Code)
	assert.Equal(t, http.StatusConflict, doUpload(h, http.MethodPut, id, []byte("second")).Code)

	got, err := store.Take(id, "u", "b")
	require.NoError(t, err)
	assert.Equal(t, "first", string(got))
}

func TestUploadHandler_EmptyBodyIs400(t *testing.T) {
	store := uploadstore.New()
	id, _, _ := store.Create("u", "b")
	assert.Equal(t, http.StatusBadRequest, doUpload(uploadHandler(store), http.MethodPut, id, nil).Code)
}

func TestUploadHandler_BudgetFullIs503AndEntryStaysPending(t *testing.T) {
	store := uploadstore.New()
	for i := 0; i < uploadstore.ByteBudget/uploadstore.MaxBytes; i++ {
		id, _, err := store.Create(fmt.Sprintf("user-%d", i), "b")
		require.NoError(t, err)
		require.NoError(t, store.BeginPut(id))
	}
	id, _, _ := store.Create("late", "b")
	h := uploadHandler(store)

	rec := doUpload(h, http.MethodPut, id, []byte("IMG"))
	assert.Equal(t, http.StatusServiceUnavailable, rec.Code)
	assert.Contains(t, rec.Body.String(), "too many uploads")
	assert.NotEmpty(t, rec.Header().Get("Retry-After"))
	_, err := store.Take(id, "late", "b")
	assert.ErrorIs(t, err, uploadstore.ErrNotReady, "a refused PUT leaves the entry pending")
}

func TestUploadHandler_OwnShareFullIs503AndSaysWhatToDo(t *testing.T) {
	store := uploadstore.New()
	for i := 0; i < 4; i++ {
		id, _, err := store.Create("u", "b")
		require.NoError(t, err)
		require.NoError(t, store.BeginPut(id))
	}
	id, _, _ := store.Create("u", "b")

	rec := doUpload(uploadHandler(store), http.MethodPut, id, []byte("IMG"))
	assert.Equal(t, http.StatusServiceUnavailable, rec.Code)
	assert.Equal(t, "you have too many uploads in progress; call add_canvas_image for one you have sent, or wait, then PUT this file again\n", rec.Body.String())
	assert.NotEmpty(t, rec.Header().Get("Retry-After"))
}

func TestUploadHandler_DeclaredOversizeIsRefusedBeforeClaiming(t *testing.T) {
	store := uploadstore.New()
	id, _, _ := store.Create("u", "b")
	req := httptest.NewRequest(http.MethodPut, uploadsPrefix+id, strings.NewReader("x"))
	req.ContentLength = uploadstore.MaxBytes + 1
	rec := httptest.NewRecorder()
	uploadHandler(store).ServeHTTP(rec, req)
	assert.Equal(t, http.StatusRequestEntityTooLarge, rec.Code)
	assert.Contains(t, rec.Body.String(), "10 MB")
	assert.NoError(t, store.BeginPut(id), "the entry was never claimed")
}

func TestUploadHandler_KnownLengthBodyIsReadWhole(t *testing.T) {
	store := uploadstore.New()
	id, _, _ := store.Create("u", "b")
	body := bytes.Repeat([]byte("ab"), 5000)
	require.Equal(t, http.StatusNoContent, doUpload(uploadHandler(store), http.MethodPut, id, body).Code)
	got, err := store.Take(id, "u", "b")
	require.NoError(t, err)
	assert.Equal(t, body, got)
}

func TestUploadHandler_BodyShorterThanDeclaredIs400AndCanRetry(t *testing.T) {
	store := uploadstore.New()
	id, _, _ := store.Create("u", "b")
	h := uploadHandler(store)
	req := httptest.NewRequest(http.MethodPut, uploadsPrefix+id, strings.NewReader("abc"))
	req.ContentLength = 10
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	assert.Equal(t, http.StatusBadRequest, rec.Code)
	assert.Equal(t, http.StatusNoContent, doUpload(h, http.MethodPut, id, []byte("abc")).Code)
}
