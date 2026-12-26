package session

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"remotecl/server/internal/proto"
)

func TestFSListDirsOnly(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"repo/.git", ".hidden", "Folder"} {
		if err := os.MkdirAll(filepath.Join(dir, name), 0755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(dir, "file"), []byte("abc"), 0600); err != nil {
		t.Fatal(err)
	}
	dirs := []proto.FSEntry{{Name: "Folder", Dir: true}, {Name: "repo", Dir: true, Git: true}}
	for _, tc := range []struct {
		params string
		want   []proto.FSEntry
	}{
		{`{}`, append(slices.Clone(dirs), proto.FSEntry{Name: "file", Size: 3})},
		{`{"dirsOnly":true}`, dirs},
		{`{"dirsOnly":true,"showHidden":true}`, append([]proto.FSEntry{{Name: ".hidden", Dir: true}}, dirs...)},
	} {
		p := proto.FSListParams{Path: dir}
		if err := json.Unmarshal([]byte(tc.params), &p); err != nil {
			t.Fatal(err)
		}
		list, err := FSList(p)
		if err != nil || !slices.Equal(list.Entries, tc.want) || list.Path != dir || list.Parent != filepath.Dir(dir) {
			t.Errorf("%s: %+v, %v", tc.params, list, err)
		}
	}
}

func TestFSListDirsOnlySymlinks(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, ".repo", ".git"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".file"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"repo", "file", "missing"} {
		if err := os.Symlink(filepath.Join(dir, "."+name), filepath.Join(dir, name)); err != nil {
			t.Skipf("symlink unavailable: %v", err)
		}
	}
	list, err := FSList(proto.FSListParams{Path: dir, DirsOnly: true})
	if err != nil || !slices.Equal(list.Entries, []proto.FSEntry{{Name: "repo", Dir: true, Git: true}}) {
		t.Fatalf("%+v, %v", list, err)
	}
}
