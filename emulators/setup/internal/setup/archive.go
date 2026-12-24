package setup

import (
	"archive/tar"
	"compress/gzip"
	"crypto/sha1"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"andr36oid/gcsetup/internal/fsx"
)

// countingReader counts the bytes read, for the setup screen's progress.
type countingReader struct {
	r  io.Reader
	fn func(int64)
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	if n > 0 && c.fn != nil {
		c.fn(int64(n))
	}
	return n, err
}

// safeRel checks an archive path: relative, no "..", no leading "/".
func safeRel(name string) (string, bool) {
	name = strings.TrimPrefix(name, "./")
	if name == "" || strings.HasPrefix(name, "/") {
		return "", false
	}
	for _, part := range strings.Split(name, "/") {
		if part == ".." {
			return "", false
		}
	}
	return strings.TrimSuffix(name, "/"), true
}

// extractTarGz unpacks a .tar.gz into dir (which must exist): folders and regular files
// only, owned by whoever runs this (tar -o). It reads the whole archive: a cut-off or
// broken one is an error (toybox's tar said nothing and exited 0 on those). progress is
// called with the compressed bytes read.
func extractTarGz(archive, dir string, progress func(int64)) error {
	f, err := os.Open(archive)
	if err != nil {
		return err
	}
	defer f.Close()
	zr, err := gzip.NewReader(&countingReader{r: f, fn: progress})
	if err != nil {
		return err
	}
	defer zr.Close()
	tr := tar.NewReader(zr)
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		rel, ok := safeRel(h.Name)
		if !ok {
			continue
		}
		dest := filepath.Join(dir, rel)
		switch h.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(dest, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
				return err
			}
			out, err := os.OpenFile(dest, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
			if err != nil {
				return err
			}
			_, err = io.Copy(out, tr)
			if cerr := out.Close(); err == nil {
				err = cerr
			}
			if err != nil {
				return err
			}
		}
	}
	// the gzip stream must end properly too
	if _, err := io.Copy(io.Discard, zr); err != nil {
		return err
	}
	return nil
}

// tarGzList lists the regular files of a .tar.gz; an error for a broken archive.
func tarGzList(archive string) ([]string, error) {
	f, err := os.Open(archive)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	zr, err := gzip.NewReader(f)
	if err != nil {
		return nil, err
	}
	tr := tar.NewReader(zr)
	var names []string
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return names, nil
		}
		if err != nil {
			return nil, err
		}
		if h.Typeflag == tar.TypeReg {
			names = append(names, strings.TrimPrefix(h.Name, "./"))
		}
	}
}

// tarGzEach calls fn for every regular file of a .tar.gz, in archive order, with a reader
// for its content.
func tarGzEach(archive string, fn func(name string, r io.Reader) error) error {
	f, err := os.Open(archive)
	if err != nil {
		return err
	}
	defer f.Close()
	zr, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	tr := tar.NewReader(zr)
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if h.Typeflag != tar.TypeReg {
			continue
		}
		if err := fn(strings.TrimPrefix(h.Name, "./"), tr); err != nil {
			return err
		}
	}
}

// archiveEnds is how much of both ends of an archive archivePrint reads.
const archiveEnds = 64 << 10

// archivePrint tells one version of a bundled .tar.gz from another without reading all of
// it: its size and both ends. The last eight bytes of a gzip file are the checksum and
// length of everything in it, so another content gives another print.
func archivePrint(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return "", err
	}
	h := sha1.New()
	fmt.Fprintf(h, "%d\n", st.Size())
	if _, err := io.Copy(h, io.NewSectionReader(f, 0, archiveEnds)); err != nil {
		return "", err
	}
	if _, err := io.Copy(h, io.NewSectionReader(f, max(0, st.Size()-archiveEnds), archiveEnds)); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// archiveSum is the SHA-1 of a bundled archive. Reading the 150 MB of cores and cheats for
// it at every start kept the card busy and pushed the home screen's files out of memory
// while it was loading, so the sum is kept in State with the archive's print and only
// taken again when the print changed (an update, a hotfix).
func (s *Setup) archiveSum(archive string) (string, error) {
	print, err := archivePrint(archive)
	if err != nil {
		return "", err
	}
	kept := s.state("sum." + baseOf(archive))
	if f := strings.Fields(fsx.ReadTrim(kept)); len(f) == 2 && f[0] == print && len(f[1]) == 40 {
		return f[1], nil
	}
	sum, err := fsx.SHA1(archive)
	if err != nil {
		return "", err
	}
	if err := fsx.WriteFileAtomic(kept, []byte(print+" "+sum+"\n")); err != nil {
		s.Log("keeping the checksum of %s failed: %v", baseOf(archive), err)
	}
	return sum, nil
}
