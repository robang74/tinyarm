package main

import (
	"log"
	"os"
	"runtime"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// The data disk gives the space of deleted files back to the host with a
// periodic FITRIM (what fstrim does) rather than the "discard" mount option:
// online discard sends a discard for every freed extent at each journal
// commit, so deleting a big tree (node_modules, a git checkout) turns into
// thousands of small requests while the user waits, each a trip through the
// emulated CPU, the virtio queue and a host fcntl. A trim walks the free-space
// bitmaps once and sends one discard per free extent, merged, in the
// background. tinyarm serves each discard by punching a hole in home.img.
const (
	// fitrim is _IOWR('X', 121, struct fstrim_range).
	fitrim = 0xC0185879
	// The first trim waits for boot and the agents' start-up to settle; it
	// returns what was deleted while the previous session ran (the kernel
	// forgets which groups it trimmed when the disk is unmounted).
	dataDiskTrimDelay    = 2 * time.Minute
	dataDiskTrimInterval = 15 * time.Minute
	// Free extents smaller than this are not worth a request.
	dataDiskTrimMinLen = 64 << 10
	// Lowest CPU priority for the trimming thread.
	dataDiskTrimNice = 19
)

// fstrimRange is struct fstrim_range; the kernel sets Len to the number of
// bytes trimmed.
type fstrimRange struct {
	Start  uint64
	Len    uint64
	MinLen uint64
}

// dataDiskMu keeps a trim and the unmount at power-off apart.
var dataDiskMu sync.Mutex

func startDataDiskTrim() {
	go func() {
		// Run the trims on a thread of their own at the lowest priority;
		// FITRIM does its work in the calling thread.
		runtime.LockOSThread()
		if err := syscall.Setpriority(syscall.PRIO_PROCESS, syscall.Gettid(), dataDiskTrimNice); err != nil {
			log.Printf("data disk: trim priority: %v", err)
		}
		time.Sleep(dataDiskTrimDelay)
		for {
			if !trimDataDisk() {
				return
			}
			time.Sleep(dataDiskTrimInterval)
		}
	}()
}

// trimDataDisk trims the mounted data disk; false once it is unmounted or
// trimming is not supported.
func trimDataDisk() bool {
	dataDiskMu.Lock()
	defer dataDiskMu.Unlock()
	if !dataDiskMounted {
		return false
	}
	trimmed, err := trimFilesystem(dataDiskMount, dataDiskTrimMinLen)
	if err != nil {
		log.Printf("data disk: trim: %v", err)
		// EOPNOTSUPP: the device takes no discards (an older host).
		return err != syscall.EOPNOTSUPP
	}
	log.Printf("data disk: trimmed %d bytes", trimmed)
	return true
}

// trimFilesystem discards the free space of the filesystem mounted at path
// and returns how many bytes it trimmed.
func trimFilesystem(path string, minLen uint64) (uint64, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	r := fstrimRange{Len: ^uint64(0), MinLen: minLen}
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), fitrim, uintptr(unsafe.Pointer(&r))); errno != 0 {
		return 0, errno
	}
	return r.Len, nil
}
