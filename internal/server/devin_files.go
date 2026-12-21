package server

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

var errDevinPath = errors.New("invalid, protected or unsupported file path")

// Match the existing Windows permissions and protected install directories,
// without imposing a workspace allowlist. The dedicated process also excludes
// its OAuth data, and the original pcagent instance's configured directories.
type devinFileGuard struct {
	logical  []string
	physical []string
}

func newDevinFileGuard(cfg Config) (*devinFileGuard, error) {
	if cfg.InstallDir == "" || !filepath.IsAbs(cfg.InstallDir) || !filepath.IsAbs(cfg.DataDir) || len(cfg.MCPProtectedDirs) == 0 {
		return nil, errors.New("Devin file mode requires absolute dedicated install/data directories and the existing protected directory")
	}
	g := &devinFileGuard{}
	dirs := append([]string{cfg.InstallDir, cfg.DataDir}, cfg.MCPProtectedDirs...)
	for _, dir := range dirs {
		if !filepath.IsAbs(dir) {
			return nil, errors.New("protected directories must be absolute")
		}
		d, err := os.Open(dir)
		if err != nil {
			return nil, fmt.Errorf("cannot open protected directory: %w", err)
		}
		st, statErr := d.Stat()
		real, _, keyErr := devinFileKey(d)
		closeErr := d.Close()
		if statErr != nil || keyErr != nil || closeErr != nil || !st.IsDir() {
			return nil, errors.New("cannot verify protected directory")
		}
		g.logical = append(g.logical, filepath.Clean(dir))
		g.physical = append(g.physical, real)
	}
	for i := 2; i < len(g.logical); i++ {
		for j := 0; j < 2; j++ {
			if devinUnder(g.logical[i], g.logical[j]) || devinUnder(g.physical[i], g.physical[j]) {
				return nil, errors.New("Devin mode must not share the existing installation or data directory")
			}
		}
	}
	return g, nil
}

func devinUnder(base, path string) bool {
	sep := string(filepath.Separator)
	if runtime.GOOS == "windows" {
		base = strings.ToLower(base)
		path = strings.ToLower(path)
	}
	return path == base || strings.HasPrefix(path, strings.TrimRight(base, sep)+sep)
}

func (g *devinFileGuard) abs(path string) (string, error) {
	p, err := filepath.Abs(path)
	if err != nil {
		return "", errDevinPath
	}
	if runtime.GOOS == "windows" {
		// Normal drive-based paths, including ordinary mapped drives. Reject
		// device/pipe namespaces, new outbound UNC paths, and named streams.
		vol := filepath.VolumeName(p)
		if len(vol) != 2 || vol[1] != ':' || strings.ContainsRune(p[2:], ':') {
			return "", errDevinPath
		}
	}
	for _, base := range g.logical {
		if devinUnder(base, p) {
			return "", errDevinPath
		}
	}
	return p, nil
}

func (g *devinFileGuard) check(f *os.File, wantDir bool) error {
	info, err := f.Stat()
	if err != nil {
		return errDevinPath
	}
	actual, links, err := devinFileKey(f)
	if err != nil || (wantDir && !info.IsDir()) || (!wantDir && (!info.Mode().IsRegular() || links != 1)) {
		return errDevinPath
	}
	for _, dir := range g.physical {
		if devinUnder(dir, actual) {
			return errDevinPath
		}
	}
	return nil
}

func (g *devinFileGuard) openDir(path string, mkdir bool) (*os.Root, error) {
	if _, err := g.abs(path); err != nil {
		return nil, err
	}
	r, err := os.OpenRoot(path)
	if mkdir && errors.Is(err, os.ErrNotExist) && filepath.Dir(path) != path {
		parent, e := g.openDir(filepath.Dir(path), true)
		if e != nil {
			return nil, e
		}
		defer parent.Close()
		name := filepath.Base(path)
		if e = parent.Mkdir(name, 0o755); e != nil && !errors.Is(e, os.ErrExist) {
			return nil, e
		}
		r, err = parent.OpenRoot(name)
	}
	if err != nil {
		return nil, err
	}
	f, err := r.Open(".")
	if err == nil {
		err = g.check(f, true)
		f.Close()
	}
	if err != nil {
		r.Close()
		return nil, err
	}
	return r, nil
}

func (g *devinFileGuard) list(path string) ([]os.DirEntry, error) {
	p, err := g.abs(path)
	if err != nil {
		return nil, err
	}
	r, err := g.openDir(p, false)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	f, err := r.Open(".")
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if err = g.check(f, true); err != nil {
		return nil, err
	}
	return f.ReadDir(-1)
}

func (g *devinFileGuard) read(path string) ([]byte, error) {
	p, err := g.abs(path)
	if err != nil {
		return nil, err
	}
	r, err := g.openDir(filepath.Dir(p), false)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	f, err := r.OpenFile(filepath.Base(p), os.O_RDONLY|devinNonblock, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if err = g.check(f, false); err != nil {
		return nil, err
	}
	return io.ReadAll(f)
}

func (g *devinFileGuard) write(path string, content []byte, mkdir bool) error {
	p, err := g.abs(path)
	if err != nil {
		return err
	}
	r, err := g.openDir(filepath.Dir(p), mkdir)
	if err != nil {
		return err
	}
	defer r.Close()
	name := filepath.Base(p)
	// Do not truncate an existing file until its actual open handle passes
	// the checks. Creation stays in the checked parent and never follows
	// a last-component link when it races with file creation.
	f, err := r.OpenFile(name, os.O_WRONLY|devinNonblock, 0)
	if errors.Is(err, os.ErrNotExist) {
		f, err = r.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL|devinNonblock, 0o644)
	}
	if err != nil {
		return err
	}
	defer f.Close()
	if err = g.check(f, false); err != nil {
		return err
	}
	if err = f.Truncate(0); err != nil {
		return err
	}
	if _, err = f.Write(content); err != nil {
		return err
	}
	return f.Close()
}
