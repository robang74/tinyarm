package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"testing"
	"unsafe"
)

func TestMke2fsArgsFormatLean(t *testing.T) {
	args := mke2fsArgs("/dev/vdb")
	want := []string{
		"-F", "-q", "-t", "ext4", "-L", "home",
		"-i", "131072",
		"-J", "size=32",
		"-E", "lazy_itable_init=1,lazy_journal_init=1,nodiscard",
		"/dev/vdb",
	}
	if !slices.Equal(args, want) {
		t.Fatalf("mke2fs args = %q, want %q", args, want)
	}
}

func TestDataDiskMountData(t *testing.T) {
	opts := strings.Split(dataDiskMountData, ",")
	for _, want := range []string{"nodelalloc", "noinit_itable"} {
		if !slices.Contains(opts, want) {
			t.Errorf("mount data %q lacks %q", dataDiskMountData, want)
		}
	}
	// Space goes back to the host through the periodic trim, not online
	// discard.
	if slices.Contains(opts, "discard") {
		t.Errorf("mount data %q enables online discard", dataDiskMountData)
	}
}

func TestFITRIMRequestNumber(t *testing.T) {
	// _IOWR(type, nr, size) on Linux (all architectures init runs on).
	const iocWrite, iocRead = 1, 2
	size := unsafe.Sizeof(fstrimRange{})
	if size != 24 {
		t.Fatalf("sizeof(fstrim_range) = %d, want 24", size)
	}
	want := uintptr((iocRead|iocWrite)<<30) | size<<16 | 'X'<<8 | 121
	if fitrim != want {
		t.Fatalf("FITRIM = %#x, want %#x", fitrim, want)
	}
}

// TestMke2fsLayout formats a sparse 16 GiB file the way init formats home.img
// and checks the layout and how much of the file mke2fs allocated. It needs
// e2fsprogs on the test host (present on Linux CI runners).
func TestMke2fsLayout(t *testing.T) {
	mke2fs, dumpe2fs := e2fsprogsTool("mke2fs"), e2fsprogsTool("dumpe2fs")
	if mke2fs == "" || dumpe2fs == "" {
		if os.Getenv("CI") == "true" {
			t.Fatal("e2fsprogs (mke2fs, dumpe2fs) is not installed on the CI runner")
		}
		t.Skip("e2fsprogs not installed")
	}
	img := filepath.Join(t.TempDir(), "home.img")
	f, err := os.Create(img)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(16 << 30); err != nil {
		t.Fatal(err)
	}
	f.Close()

	if out, err := exec.Command(mke2fs, mke2fsArgs(img)...).CombinedOutput(); err != nil {
		t.Fatalf("mke2fs: %v: %s", err, out)
	}
	out, err := exec.Command(dumpe2fs, "-h", img).CombinedOutput()
	if err != nil {
		t.Fatalf("dumpe2fs: %v: %s", err, out)
	}
	header := string(out)
	// field returns the first of names that dumpe2fs printed (the names
	// changed between e2fsprogs releases).
	field := func(names ...string) string {
		for _, name := range names {
			m := regexp.MustCompile(`(?m)^` + regexp.QuoteMeta(name) + `:\s+(.+)$`).FindStringSubmatch(header)
			if m != nil {
				return strings.TrimSpace(m[1])
			}
		}
		t.Fatalf("dumpe2fs: none of %q in\n%s", names, header)
		return ""
	}
	if got := field("Inode count"); got != "131072" {
		t.Errorf("inode count = %s, want 131072 (one per 128 KiB)", got)
	}
	if got := field("Journal size", "Total journal size"); got != "32M" {
		t.Errorf("journal size = %s, want 32M", got)
	}
	if got := field("Filesystem volume name"); got != "home" {
		t.Errorf("label = %s, want home", got)
	}

	var st syscall.Stat_t
	if err := syscall.Stat(img, &st); err != nil {
		t.Fatal(err)
	}
	allocated := st.Blocks * 512
	// Group descriptors, bitmaps and the first inode table blocks; neither
	// the inode tables nor the journal are written out.
	if allocated > 16<<20 {
		t.Errorf("mke2fs allocated %d KiB of home.img, want at most 16 MiB", allocated>>10)
	}
	t.Logf("mke2fs allocated %d KiB of a 16 GiB home.img", allocated>>10)
}

// e2fsprogsTool finds an e2fsprogs binary in PATH or the sbin directories,
// which an unprivileged user's PATH may lack.
func e2fsprogsTool(name string) string {
	if p, err := exec.LookPath(name); err == nil {
		return p
	}
	for _, dir := range []string{"/usr/sbin", "/sbin"} {
		p := filepath.Join(dir, name)
		if fi, err := os.Stat(p); err == nil && fi.Mode()&0111 != 0 {
			return p
		}
	}
	return ""
}
