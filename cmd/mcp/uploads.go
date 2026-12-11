package main

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/uploadstore"
)

// uploadsPrefix is the route for client file uploads. Caddy already sends
// /mcp/* to this server.
const uploadsPrefix = "/mcp/uploads/"

// uploadReadTimeout bounds reading one upload body: 10 MB at about 0.7 Mbit/s.
const uploadReadTimeout = 2 * time.Minute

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
		if err := store.BeginPut(id); err != nil {
			if errors.Is(err, uploadstore.ErrAlreadyPut) {
				http.Error(w, "this upload already has a file", http.StatusConflict)
				return
			}
			http.NotFound(w, r)
			return
		}
		if r.ContentLength > uploadstore.MaxBytes {
			store.AbortPut(id)
			http.Error(w, "file is larger than 10 MB", http.StatusRequestEntityTooLarge)
			return
		}

		// The server-wide read timeout (30 s) is too short for 10 MB on a slow
		// link; give the body its own deadline.
		_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(uploadReadTimeout))
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, uploadstore.MaxBytes))
		if err != nil {
			store.AbortPut(id)
			var tooBig *http.MaxBytesError
			if errors.As(err, &tooBig) {
				http.Error(w, "file is larger than 10 MB", http.StatusRequestEntityTooLarge)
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
			http.Error(w, "file is larger than 10 MB", http.StatusRequestEntityTooLarge)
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
