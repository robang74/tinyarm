package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"unsafe"
)

// The second virtio-blk drive (tinyarm config drive1) is a persistent data
// disk mounted over the container's /home. It is set up after the console
// handshake of the first round that is not a warm-up, i.e. after the point
// where tinyarm saves (cold or warm) snapshots, so a resumed machine reads the
// disk as it is now rather than as it was when the snapshot was taken.
const (
	dataDiskDevice = "/dev/vdb"
	dataDiskMount  = "/run/rootfs/home"
	// seededMarker records that the image's /home was copied onto the disk.
	seededMarker  = ".tinyarm-home-seeded"
	mke2fsPath    = "/sbin/mke2fs"
	resize2fsPath = "/sbin/resize2fs"
	blkgetsize64  = 0x80081272 // _IOR(0x12, 114, size_t)
	blkflsbuf     = 0x1261     // _IO(0x12, 97): flush a block device's buffers
	ext4Magic     = 0xEF53
)

var dataDiskMounted bool

// mke2fsArgs formats the data disk lean, so a new home.img (a sparse file
// on the host) allocates little more than what the user stores:
//   - -i 65536: one inode per 64 KiB, 64 MB of inode tables on a 16 GiB
//     disk instead of the default 256 MB (262144 inodes, enough for a few
//     node_modules trees and toolchains; resize2fs keeps the ratio when the
//     disk grows);
//   - -J size=32: a 32 MB journal instead of 128 MB (the journal is
//     written in a circle, so all of it ends up allocated);
//   - lazy_itable_init/lazy_journal_init: mke2fs writes no zeros to the
//     inode tables or the journal;
//   - nodiscard: the disk is new (no ext4 superblock), there is nothing to
//     give back, so skip discarding the whole device.
//
// Only new disks are formatted; existing ones keep their layout.
func mke2fsArgs(device string) []string {
	return []string{
		"-F", "-q", "-t", "ext4", "-L", "home",
		"-i", "65536",
		"-J", "size=32",
		"-E", "lazy_itable_init=1,lazy_journal_init=1,nodiscard",
		device,
	}
}

// dataDiskMountData is the ext4 mount data for the data disk:
//   - nodelalloc: data reaches the disk with each journal commit (5 s), so a
//     host that stops the VM abruptly loses at most a few seconds of writes;
//   - noinit_itable: the kernel's ext4lazyinit thread does not zero the
//     never-used inode tables in the background (256 MB of written zeros on
//     a default 16 GiB disk; zeros allocate on the host). ext4 never reads
//     inode table blocks past a group's used inodes, so they need no zeroing.
//
// No "discard": online discard issues a discard for each freed extent at
// every journal commit, which on the emulated CPU taxes rm -rf of big trees;
// the periodic trim (trimDataDisk) batches that instead.
const dataDiskMountData = "nodelalloc,noinit_itable"

// setupDataDisk mounts the data disk at /home inside the container rootfs,
// formatting it ext4 and seeding it from the image's /home when it is new.
// imageRootfs is the read-only image root (the overlay's lower layer).
func setupDataDisk(imageRootfs string) error {
	fi, err := os.Stat(dataDiskDevice)
	if err != nil || fi.Mode()&os.ModeDevice == 0 {
		return nil // no data disk configured
	}
	// The kernel read the disk while probing it at boot, possibly before the
	// snapshot this machine resumed from; drop those cached blocks.
	if err := flushBlockBuffers(dataDiskDevice); err != nil {
		log.Printf("data disk: flushing buffers: %v", err)
	}
	hasFS, err := hasExtFilesystem(dataDiskDevice)
	if err != nil {
		return err
	}
	if !hasFS {
		log.Printf("data disk: formatting %s", dataDiskDevice)
		// mke2fs reads getrandom() for UUIDs and hash seeds, which blocks
		// until the guest's RNG is seeded.
		if err := injectUnsafeRandomEntropy(); err != nil {
			log.Printf("data disk: %v", err)
		}
		if out, err := exec.Command(mke2fsPath, mke2fsArgs(dataDiskDevice)...).CombinedOutput(); err != nil {
			return fmt.Errorf("mke2fs %s: %v: %s", dataDiskDevice, err, out)
		}
	}
	if err := os.MkdirAll(dataDiskMount, 0755); err != nil {
		return err
	}
	if err := syscall.Mount(dataDiskDevice, dataDiskMount, "ext4", syscall.MS_NOATIME, dataDiskMountData); err != nil {
		return fmt.Errorf("mount %s on %s: %w", dataDiskDevice, dataDiskMount, err)
	}
	dataDiskMounted = true
	growDataDisk()
	startDataDiskTrim()
	if _, err := os.Stat(filepath.Join(dataDiskMount, seededMarker)); err == nil {
		return nil
	}
	// First boot on this disk (or an interrupted seed): copy the image's
	// /home without overwriting what is already there, keeping owners.
	seed := filepath.Join(imageRootfs, "home")
	entries, err := os.ReadDir(seed)
	if err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("reading %s: %w", seed, err)
	}
	log.Printf("data disk: seeding %d entries from %s", len(entries), seed)
	for _, entry := range entries {
		dst := filepath.Join(dataDiskMount, entry.Name())
		if _, err := os.Lstat(dst); err == nil {
			continue // already there (an earlier, interrupted seed)
		}
		// Copy under a temporary name, then rename: an entry is either
		// complete or absent.
		tmp := filepath.Join(dataDiskMount, ".seed-"+entry.Name())
		os.RemoveAll(tmp)
		if out, err := exec.Command("cp", "-a", filepath.Join(seed, entry.Name()), tmp).CombinedOutput(); err != nil {
			return fmt.Errorf("seeding %s: %v: %s", dst, err, out)
		}
		if err := os.Rename(tmp, dst); err != nil {
			return err
		}
	}
	if err := os.WriteFile(filepath.Join(dataDiskMount, seededMarker), nil, 0644); err != nil {
		return err
	}
	syscall.Sync()
	return nil
}

// teardownDataDisk flushes and unmounts the data disk before power-off.
func teardownDataDisk() {
	syscall.Sync()
	dataDiskMu.Lock()
	defer dataDiskMu.Unlock()
	if !dataDiskMounted {
		return
	}
	if err := syscall.Unmount(dataDiskMount, 0); err != nil {
		log.Printf("data disk: unmount: %v; remounting read-only", err)
		if err := syscall.Mount(dataDiskDevice, dataDiskMount, "", syscall.MS_REMOUNT|syscall.MS_RDONLY, ""); err != nil {
			log.Printf("data disk: remount read-only: %v", err)
		}
	}
	dataDiskMounted = false
	syscall.Sync()
}

func flushBlockBuffers(device string) error {
	f, err := os.Open(device)
	if err != nil {
		return err
	}
	defer f.Close()
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), blkflsbuf, 0); errno != 0 {
		return errno
	}
	return nil
}

// hasExtFilesystem reports whether device holds an ext2/3/4 superblock.
func hasExtFilesystem(device string) (bool, error) {
	f, err := os.Open(device)
	if err != nil {
		return false, err
	}
	defer f.Close()
	var magic [2]byte
	// The superblock starts at byte 1024; s_magic is at offset 56 in it.
	if _, err := f.ReadAt(magic[:], 1024+56); err != nil {
		if errors.Is(err, io.EOF) {
			return false, nil // too small to hold one
		}
		// Never format a disk we could not read.
		return false, err
	}
	return binary.LittleEndian.Uint16(magic[:]) == ext4Magic, nil
}

// growDataDisk grows the mounted filesystem (online) when the disk file was
// made bigger than the filesystem on it.
func growDataDisk() {
	devBytes, err := deviceBytes(dataDiskDevice)
	if err != nil {
		log.Printf("data disk: size: %v", err)
		return
	}
	var st syscall.Statfs_t
	if err := syscall.Statfs(dataDiskMount, &st); err != nil {
		return
	}
	fsBytes := uint64(st.Blocks) * uint64(st.Bsize)
	// statfs omits metadata overhead; only act on a clear difference.
	if devBytes <= fsBytes+fsBytes/8+64<<20 {
		return
	}
	log.Printf("data disk: growing filesystem (%d -> %d bytes)", fsBytes, devBytes)
	if out, err := exec.Command(resize2fsPath, dataDiskDevice).CombinedOutput(); err != nil {
		log.Printf("data disk: resize2fs: %v: %s", err, out)
	}
}

func deviceBytes(device string) (uint64, error) {
	f, err := os.Open(device)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	var size uint64
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), blkgetsize64, uintptr(unsafe.Pointer(&size))); errno != 0 {
		return 0, errno
	}
	return size, nil
}
