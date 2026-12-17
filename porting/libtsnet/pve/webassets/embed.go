package webassets

import (
	"embed"
	"io/fs"
	"net/http"
	"path"
	"strings"
)

//go:embed all:static
var staticFiles embed.FS

// NoVNCHandler serves embedded offline noVNC assets at /_bridge/novnc/.
func NoVNCHandler() http.Handler {
	return withStrictMime(subHandler("static/novnc"))
}

// XtermHandler serves embedded offline xterm.js terminal assets at /_bridge/xterm/.
func XtermHandler() http.Handler {
	return withStrictMime(subHandler("static/xterm"))
}

func subHandler(dir string) http.Handler {
	sub, err := fs.Sub(staticFiles, dir)
	if err != nil {
		panic("failed to load embedded webassets " + dir + ": " + err.Error())
	}
	return http.FileServer(http.FS(sub))
}

// withStrictMime guarantees JS ES modules and CSS always carry proper MIME types
// even inside the iOS app sandbox where /etc/mime.types is absent.
func withStrictMime(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch strings.ToLower(path.Ext(r.URL.Path)) {
		case ".js", ".mjs":
			w.Header().Set("Content-Type", "application/javascript; charset=utf-8")
		case ".css":
			w.Header().Set("Content-Type", "text/css; charset=utf-8")
		case ".html":
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
		case ".svg":
			w.Header().Set("Content-Type", "image/svg+xml")
		}
		next.ServeHTTP(w, r)
	})
}
