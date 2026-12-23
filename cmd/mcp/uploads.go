package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/tools"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/uploadstore"
)

// uploadsPrefix is the route for client file uploads. Caddy already sends
// /mcp/* to this server.
const uploadsPrefix = tools.UploadsRoutePrefix

// uploadReadTimeout bounds reading one upload body: 10 MB at about 0.7 Mbit/s.
const uploadReadTimeout = 2 * time.Minute

// tooLargeMessage is the 413 body, with the limit taken from MaxBytes.
func tooLargeMessage() string {
	return fmt.Sprintf("file is larger than %d MB", uploadstore.MaxBytes>>20)
}

// readUploadBody reads the request body, which is at most MaxBytes. With a
// known length it reads into one buffer of that size, so memory stays at one
// copy of the body. A chunked body is read with growth.
func readUploadBody(w http.ResponseWriter, r *http.Request) ([]byte, error) {
	limited := http.MaxBytesReader(w, r.Body, uploadstore.MaxBytes)
	if n := r.ContentLength; n > 0 {
		buf := make([]byte, n)
		if _, err := io.ReadFull(limited, buf); err != nil {
			return nil, err
		}
		return buf, nil
	}
	return io.ReadAll(limited)
}

// uploadHandler receives one image for a pending upload created by
// create_canvas_image_upload. There is no OAuth on this route: the unguessable
// id in the path is the capability, and the entry it names is bound to one
// user and board, expires, and takes one PUT. The handler never logs the id.
func uploadHandler(store *uploadstore.Store) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPut {
			w.Header().Set("Allow", http.MethodPut)
			http.Error(w, "use PUT", http.StatusMethodNotAllowed)
			return
		}
		id := strings.TrimPrefix(r.URL.Path, uploadsPrefix)
		if id == "" || strings.Contains(id, "/") {
			http.NotFound(w, r)
			return
		}
		if r.ContentLength > uploadstore.MaxBytes {
			http.Error(w, tooLargeMessage(), http.StatusRequestEntityTooLarge)
			return
		}
		if err := store.BeginPut(id); err != nil {
			switch {
			case errors.Is(err, uploadstore.ErrAlreadyPut):
				http.Error(w, "this upload already has a file", http.StatusConflict)
			case errors.Is(err, uploadstore.ErrUserBudget):
				w.Header().Set("Retry-After", "30")
				http.Error(w, "you have too many uploads in progress; call add_canvas_image for one you have sent, or wait, then PUT this file again", http.StatusServiceUnavailable)
			case errors.Is(err, uploadstore.ErrBudget):
				w.Header().Set("Retry-After", "30")
				http.Error(w, "the server is holding too many uploads right now; retry in a minute", http.StatusServiceUnavailable)
			default:
				http.NotFound(w, r)
			}
			return
		}

		// The server-wide read timeout (30 s) is too short for 10 MB on a slow
		// link; give the body its own deadline.
		_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(uploadReadTimeout))
		body, err := readUploadBody(w, r)
		if err != nil {
			store.AbortPut(id)
			var tooBig *http.MaxBytesError
			if errors.As(err, &tooBig) {
				http.Error(w, tooLargeMessage(), http.StatusRequestEntityTooLarge)
				return
			}
			http.Error(w, "could not read the request body", http.StatusBadRequest)
			return
		}

		switch err := store.FinishPut(id, body); {
		case err == nil:
			w.WriteHeader(http.StatusNoContent)
		case errors.Is(err, uploadstore.ErrEmpty):
			http.Error(w, "the file is empty", http.StatusBadRequest)
		case errors.Is(err, uploadstore.ErrTooLarge):
			http.Error(w, tooLargeMessage(), http.StatusRequestEntityTooLarge)
		default:
			http.NotFound(w, r)
		}
	})
}

// sweepUploads deletes expired pending uploads every interval until ctx ends,
// so abandoned files do not hold memory while no request touches the store.
func sweepUploads(ctx context.Context, store *uploadstore.Store, interval time.Duration) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			store.Sweep()
		}
	}
}
