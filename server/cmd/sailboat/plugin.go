package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"remotecl/server/internal/config"
	"remotecl/server/internal/plugins"
)

func pluginCmd(args []string) error {
	root := filepath.Join(config.DataDir(), "plugins")
	switch {
	case len(args) == 1 && args[0] == "list":
		for _, p := range plugins.Load(root) {
			fmt.Println(p.ID, p.Version, p.Name)
		}
		return nil
	case len(args) == 2 && args[0] == "install":
		p, err := plugins.Read(args[1])
		if err != nil {
			return err
		}
		if err = os.MkdirAll(root, 0700); err != nil {
			return err
		}
		source, err := filepath.Abs(args[1])
		if err != nil {
			return err
		}
		source, err = filepath.EvalSymlinks(source)
		if err != nil {
			return err
		}
		target, err := filepath.Abs(root)
		if err != nil {
			return err
		}
		target, err = filepath.EvalSymlinks(target)
		if err != nil {
			return err
		}
		if rel, err := filepath.Rel(source, target); err == nil && filepath.IsLocal(rel) {
			return errors.New("plugin source must not contain the installation directory")
		}
		dest := filepath.Join(root, p.ID)
		if _, err = os.Lstat(dest); !os.IsNotExist(err) {
			return errors.New("plugin already installed or inaccessible")
		}
		temp, err := os.MkdirTemp(root, ".install-")
		if err != nil {
			return err
		}
		defer os.RemoveAll(temp)
		stage := filepath.Join(temp, p.ID)
		if err = os.CopyFS(stage, os.DirFS(args[1])); err != nil {
			return err
		}
		staged, err := plugins.Read(stage)
		if err != nil {
			return err
		}
		if staged.Digest != p.Digest {
			return errors.New("plugin changed during installation")
		}
		if err = os.Rename(stage, dest); err != nil {
			return err
		}
		fmt.Println("Installed", p.ID, "— restart the server to load it.")
		return nil
	case len(args) == 2 && args[0] == "remove":
		id := args[1]
		if !filepath.IsLocal(id) || filepath.Base(id) != id || strings.HasPrefix(id, ".") {
			return errors.New("invalid plugin id")
		}
		backup, err := os.MkdirTemp(root, ".removed-")
		if err != nil {
			return err
		}
		dest := filepath.Join(backup, id)
		if err = os.Rename(filepath.Join(root, id), dest); err != nil {
			os.Remove(backup)
			return err
		}
		fmt.Println("Moved plugin to", dest, "— restart the server to unload it.")
		return nil
	}
	return errors.New("usage: sailboat plugin list | install DIR | remove ID")
}
