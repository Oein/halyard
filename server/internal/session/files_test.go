package session

import (
	"bytes"
	"errors"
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
