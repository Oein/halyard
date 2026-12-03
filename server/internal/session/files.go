package session

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"

	"remotecl/server/internal/proto"
)

// FSRead returns part of a file. Like fs.list it reaches anywhere the
// sailboat user can: a paired device already runs Claude Code with that reach.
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
var ErrFileChanged = errors.New("서버 원본이 바뀌었습니다. 최신 파일을 다시 열어 변경 사항을 합쳐 주세요.")

// Keep the final comparison and replacement together for Halyard uploads.
var fileUploadFinalize sync.Mutex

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
	staging := "." + name + ".halyard-upload"
	if p.ExpectedSHA256 != "" || p.UploadID != "" {
		if !p.Overwrite || !validHex(p.ExpectedSHA256, sha256.Size) || !validHex(p.UploadID, 16) {
			return proto.FSWriteResult{}, errors.New("invalid checked upload")
		}
		staging += "." + p.UploadID
	}
	if p.Done {
		fileUploadFinalize.Lock()
		defer fileUploadFinalize.Unlock()
	}
	part := filepath.Join(dir, staging)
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
		if p.ExpectedSHA256 != "" {
			if err := checkFileVersion(path, part, p.ExpectedSHA256); err != nil {
				_ = os.Remove(part)
				return proto.FSWriteResult{}, err
			}
		}
		if err := os.Rename(part, path); err != nil {
			_ = os.Remove(part)
			return proto.FSWriteResult{}, err
		}
	}
	return proto.FSWriteResult{Path: path, Size: size}, nil
}

func validHex(s string, length int) bool {
	if len(s) != length*2 {
		return false
	}
	_, err := hex.DecodeString(s)
	return err == nil
}

func checkFileVersion(path, staged, expected string) error {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() {
		return ErrFileChanged
	}
	if info.Size() > 32<<20 {
		return ErrFileChanged
	}
	original, err := os.Open(path)
	if err != nil {
		return err
	}
	defer original.Close()
	h := sha256.New()
	if _, err := io.Copy(h, io.LimitReader(original, (32<<20)+1)); err != nil {
		return err
	}
	current, err := os.Lstat(path)
	if err != nil || !os.SameFile(info, current) || info.Size() != current.Size() ||
		!info.ModTime().Equal(current.ModTime()) || hex.EncodeToString(h.Sum(nil)) != expected {
		return ErrFileChanged
	}
	return os.Chmod(staged, info.Mode().Perm())
}
