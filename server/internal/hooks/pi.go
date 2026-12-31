package hooks

import (
	_ "embed"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"

	"remotecl/server/internal/config"
)

//go:embed pi_extension.ts
var piExtension string

// WritePiExtension writes the session's pi extension (pi -e), which
// reports to sailboat and asks it before tools run, and returns its path.
// It holds the session's token: only its owner may read it.
func WritePiExtension(dir, self string, link Link) (string, error) {
	dir = filepath.Join(dir, "pi")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	s, _ := json.Marshal(self)
	l, _ := json.Marshal([]string{link.Socket, link.Session, link.Token})
	src := strings.NewReplacer("__SELF__", string(s), "__LINK__", string(l)).Replace(piExtension)
	path := filepath.Join(dir, "sailboat.ts")
	return path, config.WriteFileAtomic(path, []byte(src), 0o600)
}
