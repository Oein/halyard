package session

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"remotecl/server/internal/proto"
)

func TestFSWriteAndRead(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "a.bin")
	data := bytes.Repeat([]byte("halyard!"), proto.FSChunk/8+100) // a bit over one piece

	put := func(overwrite bool) error {
		for off := 0; off < len(data); off += proto.FSChunk {
			end := min(off+proto.FSChunk, len(data))
			if _, err := FSWrite(proto.FSWriteParams{Path: path, Data: data[off:end], Offset: int64(off), Done: end == len(data), Overwrite: overwrite}); err != nil {
				return err
			}
			if end < len(data) && !overwrite {
				if _, err := os.Stat(path); err == nil {
					t.Fatal("file appeared before the last piece")
				}
			}
		}
		return nil
	}
	if err := put(false); err != nil {
		t.Fatal(err)
	}
	if err := put(false); !errors.Is(err, ErrExists) {
		t.Fatalf("second upload: %v, want ErrExists", err)
	}
	if err := put(true); err != nil {
		t.Fatal(err)
	}
	if ents, _ := os.ReadDir(dir); len(ents) != 1 {
		t.Fatalf("left behind: %v", ents)
	}

	var got []byte
	for {
		r, err := FSRead(proto.FSReadParams{Path: path, Offset: int64(len(got))})
		if err != nil {
			t.Fatal(err)
		}
		if r.Size != int64(len(data)) {
			t.Fatalf("size %d", r.Size)
		}
		got = append(got, r.Data...)
		if len(r.Data) == 0 || int64(len(got)) == r.Size {
			break
		}
	}
	if !bytes.Equal(got, data) {
		t.Fatal("read back different bytes")
	}

	if _, err := FSWrite(proto.FSWriteParams{Path: path + "2", Data: []byte("x"), Offset: 5}); err == nil {
		t.Fatal("out-of-order piece accepted")
	}
	if _, err := FSRead(proto.FSReadParams{Path: dir}); err == nil {
		t.Fatal("read a folder")
	}
}

func TestCheckedFileUpload(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "status.md")
	original := []byte("original")
	if err := os.WriteFile(path, original, 0o600); err != nil {
		t.Fatal(err)
	}
	put := proto.FSWriteParams{
		Path: path, Overwrite: true, UploadID: "00112233445566778899aabbccddeeff",
		ExpectedSHA256: fmt.Sprintf("%x", sha256.Sum256(original)), Data: []byte("edited"),
	}
	if _, err := FSWrite(put); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("changed meanwhile"), 0o600); err != nil {
		t.Fatal(err)
	}
	put.Offset, put.Data, put.Done = int64(len(put.Data)), nil, true
	if _, err := FSWrite(put); !errors.Is(err, ErrFileChanged) {
		t.Fatalf("expected a conflict: %v", err)
	}
	got, err := os.ReadFile(path)
	if err != nil || string(got) != "changed meanwhile" {
		t.Fatalf("server file was changed: %q %v", got, err)
	}
	put.Offset, put.Data = 0, []byte("merged")
	put.ExpectedSHA256 = fmt.Sprintf("%x", sha256.Sum256(got))
	if _, err := FSWrite(put); err != nil {
		t.Fatal(err)
	}
	got, err = os.ReadFile(path)
	if err != nil || string(got) != "merged" {
		t.Fatalf("edit not saved: %q %v", got, err)
	}
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("permissions changed: %v %v", info, err)
	}
	if entries, err := os.ReadDir(dir); err != nil || len(entries) != 1 {
		t.Fatalf("upload left staging files: %v %v", entries, err)
	}
}
