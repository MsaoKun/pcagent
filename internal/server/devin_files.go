package server

import (
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
)

var errDevinPath = errors.New("invalid, protected or unsupported file path")
var errDevinTooLarge = errors.New("file or directory result exceeds the pcagent request budget")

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
	var entries []os.DirEntry
	budget := MaxBodyBytes
	for {
		batch, e := f.ReadDir(128)
		for _, entry := range batch {
			// Reserve conservatively for JSON escaping, the returned path,
			// entry metadata and the surrounding response object.
			budget -= 6*(len(p)+2*len(entry.Name())) + 160
			if budget <= 0 {
				return nil, errDevinTooLarge
			}
			entries = append(entries, entry)
		}
		if errors.Is(e, io.EOF) {
			break
		}
		if e != nil {
			return nil, e
		}
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	return entries, nil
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
	b, err := io.ReadAll(io.LimitReader(f, MaxBodyBytes+1))
	if len(b) > MaxBodyBytes {
		return nil, errDevinTooLarge
	}
	return b, err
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
	if len(content) > MaxBodyBytes {
		return errDevinTooLarge
	}
	// Validate the original handle but do not truncate it. The replacement
	// is fully staged and flushed in the very same, already opened directory.
	f, err := r.OpenFile(name, os.O_RDONLY|devinNonblock, 0)
	var old os.FileInfo
	if err == nil {
		err = g.check(f, false)
		if err == nil {
			old, err = f.Stat()
		}
		f.Close()
		if err != nil {
			return err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	tmpName := ".pcagent-file-write-" + rand.Text()
	stage, err := r.OpenFile(tmpName, os.O_WRONLY|os.O_CREATE|os.O_EXCL|devinNonblock, 0600)
	if err != nil {
		return err
	}
	defer r.Remove(tmpName)
	if err = g.check(stage, false); err != nil {
		stage.Close()
		return err
	}
	if err = devinStageFile(stage, old); err != nil {
		stage.Close()
		return err
	}
	if _, err = stage.Write(content); err != nil {
		stage.Close()
		return err
	}
	if err = stage.Sync(); err != nil {
		stage.Close()
		return err
	}
	if err = stage.Close(); err != nil {
		return err
	}
	// Refuse a destination changed since the initial inspection rather
	// than silently replacing a different file.
	if old != nil {
		f, err = r.OpenFile(name, os.O_RDONLY|devinNonblock, 0)
		if err != nil {
			return err
		}
		now, e := f.Stat()
		if e == nil {
			e = g.check(f, false)
		}
		f.Close()
		if e != nil || !os.SameFile(old, now) || !old.ModTime().Equal(now.ModTime()) || old.Size() != now.Size() {
			return errors.New("destination changed; not replaced")
		}
	}
	parent, err := r.Open(".")
	if err != nil {
		return err
	}
	defer parent.Close()
	if err = g.check(parent, true); err != nil {
		return err
	}
	return devinCommitFile(r, parent, tmpName, name, old != nil)
}
