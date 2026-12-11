package webassets

import (
	"embed"
	"io/fs"
	"net/http"
)

//go:embed all:static
var staticFiles embed.FS

// NoVNCHandler serves embedded offline noVNC assets at /_bridge/novnc/.
func NoVNCHandler() http.Handler {
	return subHandler("static/novnc")
}

// XtermHandler serves embedded offline xterm.js terminal assets at /_bridge/xterm/.
func XtermHandler() http.Handler {
	return subHandler("static/xterm")
}

func subHandler(dir string) http.Handler {
	sub, err := fs.Sub(staticFiles, dir)
	if err != nil {
		panic("failed to load embedded webassets " + dir + ": " + err.Error())
	}
	return http.FileServer(http.FS(sub))
}
