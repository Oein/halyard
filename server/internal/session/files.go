package session

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"remotecl/server/internal/proto"
)

// FSRead returns part of a file. Like fs.list it reaches anywhere the
// rcld user can: a paired device already runs Claude Code with that reach.
func FSRead(p proto.FSReadParams) (proto.FSReadResult, error) {
	path, err := filepath.Abs(expandHome(p.Path))
	if err != nil {
		return proto.FSReadResult{}, err
	}
	f, err := os.Open(path)
	if err != nil {
		return proto.FSReadResult{}, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return proto.FSReadResult{}, err
	}
	if fi.IsDir() {
		return proto.FSReadResult{}, fmt.Errorf("%s is a folder", path)
	}
	limit := p.Limit
	if limit <= 0 || limit > proto.FSChunk {
		limit = proto.FSChunk
	}
	if p.Offset < 0 || p.Offset > fi.Size() {
		return proto.FSReadResult{}, errors.New("offset is outside the file")
	}
	buf := make([]byte, min(int64(limit), fi.Size()-p.Offset))
	n, err := f.ReadAt(buf, p.Offset)
	if err != nil && !errors.Is(err, io.EOF) {
		return proto.FSReadResult{}, err
	}
	return proto.FSReadResult{Data: buf[:n], Size: fi.Size()}, nil
}

// ErrExists is returned for an upload over an existing file without
// Overwrite.
var ErrExists = errors.New("a file with that name already exists")

// FSWrite takes one piece of an upload.
func FSWrite(p proto.FSWriteParams) (proto.FSWriteResult, error) {
	path, err := filepath.Abs(expandHome(p.Path))
	if err != nil {
		return proto.FSWriteResult{}, err
	}
	if len(p.Data) > proto.FSChunk {
		return proto.FSWriteResult{}, fmt.Errorf("pieces are at most %d bytes", proto.FSChunk)
	}
	dir, name := filepath.Split(path)
	if fi, err := os.Stat(dir); err != nil || !fi.IsDir() {
		return proto.FSWriteResult{}, fmt.Errorf("no folder %s", dir)
	}
	if fi, err := os.Stat(path); err == nil && (fi.IsDir() || !p.Overwrite) {
		if fi.IsDir() {
			return proto.FSWriteResult{}, fmt.Errorf("%s is a folder", path)
		}
		return proto.FSWriteResult{}, ErrExists
	}
	part := filepath.Join(dir, "."+name+".halyard-upload")
	flags := os.O_WRONLY | os.O_CREATE
	if p.Offset == 0 {
		flags |= os.O_TRUNC
	}
	f, err := os.OpenFile(part, flags, 0o644)
	if err != nil {
		return proto.FSWriteResult{}, err
	}
	fi, err := f.Stat()
	if err == nil && fi.Size() != p.Offset {
		err = fmt.Errorf("upload is at %d bytes, not %d; start again", fi.Size(), p.Offset)
	}
	if err == nil {
		_, err = f.WriteAt(p.Data, p.Offset)
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		_ = os.Remove(part)
		return proto.FSWriteResult{}, err
	}
	size := p.Offset + int64(len(p.Data))
	if p.Done {
		if err := os.Rename(part, path); err != nil {
			_ = os.Remove(part)
			return proto.FSWriteResult{}, err
		}
	}
	return proto.FSWriteResult{Path: path, Size: size}, nil
}
