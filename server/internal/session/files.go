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
	"time"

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
	return proto.FSReadResult{Data: buf[:n], Size: fi.Size(), ModTime: fi.ModTime().UnixMilli()}, nil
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
	staging := "." + name + ".halyard-upload"
	if p.ExpectedSHA256 != "" || p.UploadID != "" {
		if !p.Overwrite || !validHex(p.ExpectedSHA256, sha256.Size) || !validHex(p.UploadID, 16) {
			return proto.FSWriteResult{}, errors.New("invalid checked upload")
		}
		staging += "." + p.UploadID
	}
	part := filepath.Join(dir, staging)
	size := p.Offset + int64(len(p.Data))
	if p.Done {
		fileUploadFinalize.Lock()
		defer fileUploadFinalize.Unlock()
		if sentAlready(part, path, p.Offset, p.Data) {
			return proto.FSWriteResult{Path: path, Size: size}, nil
		}
	}
	if fi, err := os.Stat(path); err == nil && (fi.IsDir() || !p.Overwrite) {
		if fi.IsDir() {
			return proto.FSWriteResult{}, fmt.Errorf("%s is a folder", path)
		}
		return proto.FSWriteResult{}, ErrExists
	}
	flags := os.O_WRONLY | os.O_CREATE
	if p.Offset == 0 {
		flags |= os.O_TRUNC
	}
	f, err := os.OpenFile(part, flags, 0o644)
	if err != nil {
		return proto.FSWriteResult{}, err
	}
	err = pieceAt(f, p.Offset)
	if err == nil {
		_, err = f.WriteAt(p.Data, p.Offset)
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		dropPart(part)
		return proto.FSWriteResult{}, err
	}
	if !p.Done {
		keepPart(part)
		return proto.FSWriteResult{Path: path, Size: size}, nil
	}
	if p.ExpectedSHA256 != "" {
		if err := checkFileVersion(path, part, p.ExpectedSHA256); err != nil {
			dropPart(part)
			return proto.FSWriteResult{}, err
		}
	}
	if err := os.Rename(part, path); err != nil {
		dropPart(part)
		return proto.FSWriteResult{}, err
	}
	forgetPart(part)
	noteSent(part, path, p.Offset, p.Data)
	return proto.FSWriteResult{Path: path, Size: size}, nil
}

// An upload that stops coming (the device gone, the app closed) leaves the
// pieces it sent in a hidden file. It waits partFor for the next piece,
// long past the minutes a device waits for its connection, and then goes.
// A sailboat that restarts meanwhile forgets to: that one file stays.
var partFor = time.Hour

var (
	partMu sync.Mutex
	parts  = map[string]*time.Timer{}
)

// keepPart starts the wait for the piece after the one just put in part.
func keepPart(part string) {
	partMu.Lock()
	defer partMu.Unlock()
	if t := parts[part]; t != nil {
		t.Stop()
	}
	var t *time.Timer
	t = time.AfterFunc(partFor, func() {
		partMu.Lock()
		mine := parts[part] == t
		if mine {
			delete(parts, part)
		}
		partMu.Unlock()
		// Not the pieces of an upload that began again in this instant.
		if mine {
			_ = os.Remove(part)
		}
	})
	parts[part] = t
}

// forgetPart ends the wait for part, which became its file.
func forgetPart(part string) {
	partMu.Lock()
	defer partMu.Unlock()
	if t := parts[part]; t != nil {
		t.Stop()
		delete(parts, part)
	}
}

// dropPart removes part, the pieces of an upload that failed.
func dropPart(part string) {
	forgetPart(part)
	_ = os.Remove(part)
}

// A device whose connection broke under a piece sends that piece again
// once it is back, not knowing whether the first one arrived. The upload
// goes on either way.

// pieceAt readies f, an upload's pieces so far, for the one that starts
// at offset: a piece that is already there is written over.
func pieceAt(f *os.File, offset int64) error {
	fi, err := f.Stat()
	if err != nil {
		return err
	}
	switch {
	case fi.Size() < offset:
		return fmt.Errorf("upload is at %d bytes, not %d; start again", fi.Size(), offset)
	case fi.Size() > offset:
		return f.Truncate(offset)
	}
	return nil
}

// sentUpload is how an upload ended: with which last piece, as which file.
type sentUpload struct {
	offset int64
	sum    [sha256.Size]byte
	size   int64
	mod    time.Time
	at     time.Time
}

// sentFor is how long an upload's last piece is known when it comes again.
const sentFor = 10 * time.Minute

var (
	sentMu      sync.Mutex
	sentUploads = map[string]sentUpload{} // by the file its pieces collected in
)

// noteSent remembers that the upload collected in part became the file at
// path with the piece data at offset.
func noteSent(part, path string, offset int64, data []byte) {
	fi, err := os.Stat(path)
	if err != nil {
		return
	}
	sentMu.Lock()
	defer sentMu.Unlock()
	now := time.Now()
	for k, s := range sentUploads {
		if now.Sub(s.at) > sentFor {
			delete(sentUploads, k)
		}
	}
	sentUploads[part] = sentUpload{offset: offset, sum: sha256.Sum256(data), size: fi.Size(), mod: fi.ModTime(), at: now}
}

// sentAlready reports whether the last piece of an upload is one that
// already made the file at path, which is still as that upload left it.
// The pieces before it are gone with the file they collected in: if that
// file is there, this is another upload, however alike its end.
func sentAlready(part, path string, offset int64, data []byte) bool {
	sentMu.Lock()
	s, ok := sentUploads[part]
	sentMu.Unlock()
	if !ok || s.offset != offset || time.Since(s.at) > sentFor || s.sum != sha256.Sum256(data) {
		return false
	}
	if offset > 0 {
		if _, err := os.Lstat(part); err == nil {
			return false
		}
	}
	fi, err := os.Stat(path)
	return err == nil && fi.Mode().IsRegular() && fi.Size() == s.size && fi.ModTime().Equal(s.mod)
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
