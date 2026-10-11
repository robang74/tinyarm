package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"

	runtimespec "github.com/opencontainers/runtime-spec/specs-go"
	inittype "github.com/xlabos/layers-converter/assets/cmd/init/types"
)

// The direct path runs the spec's process without a container runtime. The VM
// is the isolation boundary, so what runc adds inside it (PID, IPC and UTS
// namespaces, capability dropping, masked /proc and /sys paths, the device
// cgroup, seccomp) is left out. What the direct path keeps:
//
//   - its own mount namespace, entered with pivot_root (not chroot): the
//     kernel refuses new user namespaces to a chrooted process, which breaks
//     `unshare -U` and bubblewrap sandboxes. Each run gets a fresh namespace,
//     so nothing stacks up in init's mounts across rounds or snapshot resumes;
//   - the spec's mounts: a fresh, unmasked /proc, the VM's devtmpfs for /dev
//     (every node, the hvc consoles and the data disk included) with a private
//     devpts instance (/dev/pts, /dev/ptmx), /dev/shm and /dev/mqueue, a
//     read-only sysfs, cgroup2, and the binds (9p shares, the workspace);
//   - the spec's user (uid, gid, groups), environment (HOME from the image's
//     /etc/passwd when unset), working directory, rlimits, umask, hostname,
//     and PATH lookup in the new root;
//   - runc's process model: the command runs in its own session (with the
//     console as controlling terminal when the spec asks for a terminal) and
//     its own cgroup, and when it exits every process it left behind is
//     killed, as the end of runc's PID namespace did, so a warm-up round
//     leaves nothing running into a snapshot.
//
// init cannot pivot_root itself (it stays in the VM's root for the next round
// and power-off), and Go runs no code between clone and exec, so init starts
// itself again as a helper (argv[0] directExecName) in a new mount namespace.
// The helper builds the root, switches to it, drops to the spec's user and
// execs the command; it reads what to do (directRun) from fd 3.

// useDirect reports whether the command runs without runc: on request ("d: 1"),
// or always when the init ISO ships no runc.
func useDirect(cfg inittype.BootConfig, info runtimeFlags) bool {
	return info.direct || cfg.Direct
}

const (
	// directExecName is argv[0] of init started as the direct-path helper.
	directExecName = "tinyarm-direct-exec"
	// directRunFD carries the run (directRun, JSON) to the helper.
	directRunFD = 3

	directDevSource = "/dev"
	// directCgroupName holds the commands' cgroups (under /sys/fs/cgroup) when
	// the spec names none.
	directCgroupName = "tinyarm-direct"

	// devpts gets a private instance, mounted as runc mounts it: ptys belong
	// to group tty (5) with mode 620, and ptmx is usable by everyone. Without
	// devpts in the root, openpty(3) fails (sudo: "unable to allocate pty").
	directDevptsData = "newinstance,ptmxmode=0666,mode=0620,gid=5"
)

// directMount is one mount(2) call of the direct path's mount plan.
type directMount struct {
	Source string  `json:"source"`
	Target string  `json:"target"` // absolute, under the new root
	FSType string  `json:"fstype,omitempty"`
	Flags  uintptr `json:"flags,omitempty"`
	Data   string  `json:"data,omitempty"`
	// RemountRO: a bind that is remounted read-only after it is made.
	RemountRO bool `json:"remount_ro,omitempty"`
	// Optional: a failure is reported, not fatal.
	Optional bool `json:"optional,omitempty"`
}

var mountOptionFlags = map[string]struct {
	clear bool
	flag  uintptr
}{
	"ro":          {false, syscall.MS_RDONLY},
	"rw":          {true, syscall.MS_RDONLY},
	"nosuid":      {false, syscall.MS_NOSUID},
	"suid":        {true, syscall.MS_NOSUID},
	"nodev":       {false, syscall.MS_NODEV},
	"dev":         {true, syscall.MS_NODEV},
	"noexec":      {false, syscall.MS_NOEXEC},
	"exec":        {true, syscall.MS_NOEXEC},
	"sync":        {false, syscall.MS_SYNCHRONOUS},
	"async":       {true, syscall.MS_SYNCHRONOUS},
	"dirsync":     {false, syscall.MS_DIRSYNC},
	"mand":        {false, syscall.MS_MANDLOCK},
	"nomand":      {true, syscall.MS_MANDLOCK},
	"atime":       {true, syscall.MS_NOATIME},
	"noatime":     {false, syscall.MS_NOATIME},
	"diratime":    {true, syscall.MS_NODIRATIME},
	"nodiratime":  {false, syscall.MS_NODIRATIME},
	"bind":        {false, syscall.MS_BIND},
	"rbind":       {false, syscall.MS_BIND | syscall.MS_REC},
	"relatime":    {false, syscall.MS_RELATIME},
	"norelatime":  {true, syscall.MS_RELATIME},
	"strictatime": {false, syscall.MS_STRICTATIME},
}

// Propagation options; every mount of the direct path is private.
var mountPropagationOptions = map[string]bool{
	"private": true, "rprivate": true, "shared": true, "rshared": true,
	"slave": true, "rslave": true, "unbindable": true, "runbindable": true,
}

// directMountPlan turns the spec's mounts into mount calls under root, in
// order. The spec's /dev tmpfs (which runc fills with device nodes) becomes a
// bind of the VM's devtmpfs; /dev/pts (with /dev/ptmx), /dev/shm and
// /dev/mqueue are added when the spec lacks them, since programs rely on them
// (openpty, POSIX shared memory and message queues).
func directMountPlan(root string, mounts []runtimespec.Mount) []directMount {
	var out []directMount
	seen := map[string]bool{}
	devAt := -1
	for _, m := range mounts {
		if m.Destination == "" {
			continue
		}
		dst := filepath.Clean("/" + m.Destination)
		target := filepath.Join(root, dst)
		seen[dst] = true
		if dst == "/dev" && m.Type == "tmpfs" {
			out = append(out, directMount{Source: directDevSource, Target: target, Flags: syscall.MS_BIND})
			devAt = len(out) - 1
			continue
		}
		var flags uintptr
		var data []string
		for _, o := range m.Options {
			if f, ok := mountOptionFlags[o]; ok {
				if f.clear {
					flags &^= f.flag
				} else {
					flags |= f.flag
				}
				continue
			}
			if mountPropagationOptions[o] {
				continue
			}
			data = append(data, o)
		}
		if m.Type == "bind" {
			flags |= syscall.MS_BIND
		}
		dm := directMount{Source: m.Source, Target: target}
		switch {
		case flags&syscall.MS_BIND != 0:
			// A bind ignores the other flags; read-only takes a remount.
			dm.Flags = flags & (syscall.MS_BIND | syscall.MS_REC)
			dm.RemountRO = flags&syscall.MS_RDONLY != 0
		case dst == "/dev/pts" && m.Type == "devpts":
			dm.FSType, dm.Flags, dm.Data = "devpts", flags, directDevptsData
		default:
			dm.FSType, dm.Flags, dm.Data = m.Type, flags, strings.Join(data, ",")
		}
		out = append(out, dm)
		if dst == "/dev/pts" {
			out = append(out, directPtmxMount(root))
		}
	}
	if devAt < 0 && !seen["/dev"] {
		// No /dev in the spec: still give the command the VM's devices.
		out = append([]directMount{{Source: directDevSource, Target: filepath.Join(root, "dev"), Flags: syscall.MS_BIND}}, out...)
		devAt = 0
	}
	if devAt >= 0 {
		// Missing /dev submounts go right after /dev.
		var extra []directMount
		if !seen["/dev/pts"] {
			extra = append(extra, directMount{
				Source: "devpts", Target: filepath.Join(root, "dev/pts"), FSType: "devpts",
				Flags: syscall.MS_NOSUID | syscall.MS_NOEXEC, Data: directDevptsData,
			}, directPtmxMount(root))
		}
		if !seen["/dev/shm"] {
			extra = append(extra, directMount{
				Source: "shm", Target: filepath.Join(root, "dev/shm"), FSType: "tmpfs",
				Flags: syscall.MS_NOSUID | syscall.MS_NODEV | syscall.MS_NOEXEC, Data: "mode=1777",
			})
		}
		if !seen["/dev/mqueue"] {
			extra = append(extra, directMount{
				Source: "mqueue", Target: filepath.Join(root, "dev/mqueue"), FSType: "mqueue",
				Flags: syscall.MS_NOSUID | syscall.MS_NODEV | syscall.MS_NOEXEC, Optional: true,
			})
		}
		rest := append([]directMount(nil), out[devAt+1:]...)
		out = append(append(out[:devAt+1], extra...), rest...)
	}
	return out
}

// directPtmxMount binds the devpts instance's ptmx over /dev/ptmx (runc makes
// /dev/ptmx a symlink to pts/ptmx; the devtmpfs node is shared with init's
// /dev, so it is covered instead of replaced).
func directPtmxMount(root string) directMount {
	return directMount{
		Source: filepath.Join(root, "dev/pts/ptmx"),
		Target: filepath.Join(root, "dev/ptmx"),
		Flags:  syscall.MS_BIND,
	}
}

func applyDirectMounts(plan []directMount) error {
	for _, m := range plan {
		if err := applyDirectMount(m); err != nil {
			if m.Optional {
				fmt.Fprintf(os.Stderr, "init: direct: %v\n", err)
				continue
			}
			return err
		}
	}
	return nil
}

func applyDirectMount(m directMount) error {
	if err := mkdirMountTarget(m); err != nil {
		return fmt.Errorf("creating mount point %q: %w", m.Target, err)
	}
	if err := syscall.Mount(m.Source, m.Target, m.FSType, m.Flags, m.Data); err != nil {
		return fmt.Errorf("mounting %q (%s) on %q: %w", m.Source, m.FSType, m.Target, err)
	}
	if m.RemountRO {
		if err := syscall.Mount("", m.Target, "", syscall.MS_REMOUNT|syscall.MS_BIND|syscall.MS_RDONLY|(m.Flags&syscall.MS_REC), ""); err != nil {
			return fmt.Errorf("remounting %q read-only: %w", m.Target, err)
		}
	}
	if m.Source == directDevSource && m.Flags&syscall.MS_BIND != 0 {
		ensureDevSymlinks(m.Target)
	}
	return nil
}

// mkdirMountTarget creates a mount point; a bind of a file gets a file.
func mkdirMountTarget(m directMount) error {
	if fi, err := os.Lstat(m.Target); err == nil && (fi.IsDir() || m.Flags&syscall.MS_BIND != 0) {
		return nil
	}
	if m.Flags&syscall.MS_BIND != 0 {
		if fi, err := os.Stat(m.Source); err == nil && !fi.IsDir() {
			if err := os.MkdirAll(filepath.Dir(m.Target), 0755); err != nil {
				return err
			}
			f, err := os.OpenFile(m.Target, os.O_CREATE|os.O_RDONLY, 0644)
			if err != nil {
				return err
			}
			return f.Close()
		}
	}
	return os.MkdirAll(m.Target, 0755)
}

// ensureDevSymlinks adds the /dev symlinks runc creates and devtmpfs lacks.
func ensureDevSymlinks(dev string) {
	for name, target := range map[string]string{
		"fd":     "/proc/self/fd",
		"stdin":  "/proc/self/fd/0",
		"stdout": "/proc/self/fd/1",
		"stderr": "/proc/self/fd/2",
	} {
		if _, err := os.Lstat(filepath.Join(dev, name)); err == nil {
			continue
		}
		if err := os.Symlink(target, filepath.Join(dev, name)); err != nil {
			fmt.Fprintf(os.Stderr, "init: direct: /dev/%s: %v\n", name, err)
		}
	}
}

// pivotRoot makes root (a mount point) the root of the mount namespace and
// detaches the old root, the way runc does: pivot_root(".", ".") stacks the
// old root under the new one, which an MNT_DETACH unmount then removes.
func pivotRoot(root string) error {
	oldRoot, err := syscall.Open("/", syscall.O_DIRECTORY|syscall.O_RDONLY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("opening old root: %w", err)
	}
	defer syscall.Close(oldRoot)
	newRoot, err := syscall.Open(root, syscall.O_DIRECTORY|syscall.O_RDONLY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("opening new root: %w", err)
	}
	defer syscall.Close(newRoot)
	if err := syscall.Fchdir(newRoot); err != nil {
		return err
	}
	if err := syscall.PivotRoot(".", "."); err != nil {
		return fmt.Errorf("pivot_root %q: %w", root, err)
	}
	if err := syscall.Fchdir(oldRoot); err != nil {
		return err
	}
	// Keep the unmount from reaching mounts shared with the old root.
	if err := syscall.Mount("", ".", "", syscall.MS_SLAVE|syscall.MS_REC, ""); err != nil {
		return fmt.Errorf("making the old root a slave: %w", err)
	}
	if err := syscall.Unmount(".", syscall.MNT_DETACH); err != nil {
		return fmt.Errorf("unmounting the old root: %w", err)
	}
	return syscall.Chdir("/")
}

// lookPathIn finds the executable for file inside root, the way execvp would
// in the container: names with a slash are taken as they are, others are
// searched in PATH from env. It returns the path inside root.
func lookPathIn(root, file string, env []string) (string, error) {
	if strings.Contains(file, "/") {
		return file, nil
	}
	path := "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
	for _, kv := range env {
		if v, ok := strings.CutPrefix(kv, "PATH="); ok {
			path = v
		}
	}
	for _, dir := range filepath.SplitList(path) {
		if dir == "" {
			dir = "."
		}
		candidate := filepath.Join(dir, file)
		fi, err := os.Stat(filepath.Join(root, candidate))
		if err == nil && fi.Mode().IsRegular() && fi.Mode().Perm()&0111 != 0 {
			return candidate, nil
		}
	}
	return "", fmt.Errorf("%q: executable file not found in $PATH", file)
}

// homeDir returns the home directory of uid from root's /etc/passwd, "/" when
// it has none (what runc sets HOME to when the spec does not).
func homeDir(root string, uid uint32) string {
	f, err := os.Open(filepath.Join(root, "etc", "passwd"))
	if err != nil {
		return "/"
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		fields := strings.Split(sc.Text(), ":")
		if len(fields) < 6 {
			continue
		}
		if id, err := strconv.ParseUint(fields[2], 10, 32); err == nil && uint32(id) == uid && fields[5] != "" {
			return fields[5]
		}
	}
	return "/"
}

func hasEnv(env []string, name string) bool {
	for _, kv := range env {
		if strings.HasPrefix(kv, name+"=") {
			return true
		}
	}
	return false
}

// directEnv is the command's environment: the spec's, with HOME from root's
// /etc/passwd when the spec has none.
func directEnv(root string, p *runtimespec.Process) []string {
	env := append([]string(nil), p.Env...)
	if !hasEnv(env, "HOME") {
		env = append(env, "HOME="+homeDir(root, p.User.UID))
	}
	return env
}

var rlimitResources = map[string]int{
	"RLIMIT_CPU":        0,
	"RLIMIT_FSIZE":      1,
	"RLIMIT_DATA":       2,
	"RLIMIT_STACK":      3,
	"RLIMIT_CORE":       4,
	"RLIMIT_RSS":        5,
	"RLIMIT_NPROC":      6,
	"RLIMIT_NOFILE":     7,
	"RLIMIT_MEMLOCK":    8,
	"RLIMIT_AS":         9,
	"RLIMIT_LOCKS":      10,
	"RLIMIT_SIGPENDING": 11,
	"RLIMIT_MSGQUEUE":   12,
	"RLIMIT_NICE":       13,
	"RLIMIT_RTPRIO":     14,
	"RLIMIT_RTTIME":     15,
}

func setRlimits(limits []runtimespec.POSIXRlimit) error {
	for _, l := range limits {
		resource, ok := rlimitResources[l.Type]
		if !ok {
			return fmt.Errorf("unknown rlimit %q", l.Type)
		}
		if err := syscall.Setrlimit(resource, &syscall.Rlimit{Cur: l.Soft, Max: l.Hard}); err != nil {
			return fmt.Errorf("setting %s: %w", l.Type, err)
		}
	}
	return nil
}

func validateDirectSpec(s runtimespec.Spec) error {
	if s.Root == nil || s.Root.Path == "" {
		return fmt.Errorf("spec root path is empty")
	}
	if s.Process == nil || len(s.Process.Args) == 0 {
		return fmt.Errorf("spec process args are empty")
	}
	return nil
}

// directRun is what the helper needs from the spec, prepared by init: the
// helper starts on an emulated CPU, where decoding a whole runtime spec is a
// noticeable part of a short command's run.
type directRun struct {
	Root     string                    `json:"root"`
	Readonly bool                      `json:"readonly,omitempty"`
	Mounts   []directMount             `json:"mounts"`
	Args     []string                  `json:"args"`
	Env      []string                  `json:"env"`
	Cwd      string                    `json:"cwd"`
	UID      uint32                    `json:"uid"`
	GID      uint32                    `json:"gid"`
	Groups   []uint32                  `json:"groups,omitempty"`
	Umask    *uint32                   `json:"umask,omitempty"`
	Rlimits  []runtimespec.POSIXRlimit `json:"rlimits,omitempty"`
}

// newDirectRun prepares the run of the spec's process: the mount plan, the
// environment (HOME from the image's /etc/passwd when unset) and the user.
func newDirectRun(s runtimespec.Spec) (directRun, error) {
	if err := validateDirectSpec(s); err != nil {
		return directRun{}, err
	}
	root := filepath.Clean(s.Root.Path)
	p := s.Process
	cwd := p.Cwd
	if cwd == "" {
		cwd = "/"
	}
	return directRun{
		Root:     root,
		Readonly: s.Root.Readonly,
		Mounts:   directMountPlan(root, s.Mounts),
		Args:     append([]string(nil), p.Args...),
		Env:      directEnv(root, p),
		Cwd:      cwd,
		UID:      p.User.UID,
		GID:      p.User.GID,
		Groups:   append([]uint32(nil), p.User.AdditionalGids...),
		Umask:    p.User.Umask,
		Rlimits:  p.Rlimits,
	}, nil
}

// directExecMain is the helper: it runs in a new mount namespace, builds the
// root from the run it reads on fd 3, enters it and execs the command. It
// returns only on failure.
func directExecMain() error {
	f := os.NewFile(directRunFD, "run")
	data, err := io.ReadAll(f)
	f.Close()
	if err != nil {
		return fmt.Errorf("reading the run: %w", err)
	}
	var r directRun
	if err := json.Unmarshal(data, &r); err != nil {
		return fmt.Errorf("parsing the run: %w", err)
	}
	if r.Root == "" || len(r.Args) == 0 {
		return fmt.Errorf("no root or no command")
	}
	// Nothing mounted here may reach init's namespace.
	if err := syscall.Mount("", "/", "", syscall.MS_REC|syscall.MS_PRIVATE, ""); err != nil {
		return fmt.Errorf("making mounts private: %w", err)
	}
	// pivot_root needs the new root to be a mount point.
	if err := syscall.Mount(r.Root, r.Root, "", syscall.MS_BIND|syscall.MS_REC, ""); err != nil {
		return fmt.Errorf("binding %q onto itself: %w", r.Root, err)
	}
	if err := applyDirectMounts(r.Mounts); err != nil {
		return err
	}
	if r.Readonly {
		if err := syscall.Mount("", r.Root, "", syscall.MS_REMOUNT|syscall.MS_BIND|syscall.MS_RDONLY, ""); err != nil {
			return fmt.Errorf("remounting the root read-only: %w", err)
		}
	}
	if err := pivotRoot(r.Root); err != nil {
		return err
	}
	path, err := lookPathIn("/", r.Args[0], r.Env)
	if err != nil {
		return err
	}
	if err := setRlimits(r.Rlimits); err != nil {
		return err
	}
	if r.Umask != nil {
		syscall.Umask(int(*r.Umask))
	}
	if err := syscall.Chdir(r.Cwd); err != nil {
		return fmt.Errorf("cwd %q: %w", r.Cwd, err)
	}
	groups := make([]int, len(r.Groups))
	for i, g := range r.Groups {
		groups[i] = int(g)
	}
	if err := syscall.Setgroups(groups); err != nil {
		return fmt.Errorf("setgroups: %w", err)
	}
	if err := syscall.Setgid(int(r.GID)); err != nil {
		return fmt.Errorf("setgid %d: %w", r.GID, err)
	}
	if err := syscall.Setuid(int(r.UID)); err != nil {
		return fmt.Errorf("setuid %d: %w", r.UID, err)
	}
	return syscall.Exec(path, r.Args, r.Env)
}

func isTerminal(f *os.File) bool {
	var termios syscall.Termios
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), syscall.TCGETS, uintptr(unsafe.Pointer(&termios)))
	return errno == 0
}

// directCgroupDir is the parent of the runs' cgroups: the spec's cgroupsPath
// (a plain path) under /sys/fs/cgroup, else directCgroupName.
func directCgroupDir(s runtimespec.Spec) string {
	name := ""
	if s.Linux != nil && s.Linux.CgroupsPath != "" && !strings.Contains(s.Linux.CgroupsPath, ":") {
		name = strings.Trim(filepath.Clean("/"+s.Linux.CgroupsPath), "/")
	}
	if name == "" {
		name = directCgroupName
	}
	return filepath.Join("/sys/fs/cgroup", name)
}

// directRuns numbers the direct runs, for their cgroup names.
var directRuns int

// directCgroup creates a new cgroup for one run under directCgroupDir and
// returns its directory and an open fd for clone3(CLONE_INTO_CGROUP); "" when
// cgroups are unavailable. Each run gets its own: a cgroup that was killed
// once has a kill sequence its parent lacks, and some kernels kill a child
// cloned into such a cgroup at once.
func directCgroup(s runtimespec.Spec) (string, *os.File) {
	directRuns++
	dir := filepath.Join(directCgroupDir(s), strconv.Itoa(directRuns))
	if err := os.MkdirAll(dir, 0755); err != nil {
		log.Printf("direct: cgroup %q: %v", dir, err)
		return "", nil
	}
	f, err := os.Open(dir)
	if err != nil {
		log.Printf("direct: cgroup %q: %v", dir, err)
		os.Remove(dir)
		return "", nil
	}
	return dir, f
}

// killCgroup kills every process left in the cgroup and waits until it is
// empty.
func killCgroup(dir string) {
	empty := func() bool {
		events, err := os.ReadFile(filepath.Join(dir, "cgroup.events"))
		return err != nil || strings.Contains(string(events), "populated 0")
	}
	if empty() {
		return
	}
	if err := os.WriteFile(filepath.Join(dir, "cgroup.kill"), []byte("1"), 0); err != nil {
		log.Printf("direct: cgroup.kill: %v", err)
		return
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		reapZombies()
		if empty() {
			return
		}
		time.Sleep(2 * time.Millisecond)
	}
	log.Printf("direct: processes left in %s", dir)
}

// removeCgroup removes a run's cgroup once it is empty.
func removeCgroup(dir string) {
	if err := os.Remove(dir); err != nil {
		log.Printf("direct: removing cgroup %s: %v", dir, err)
	}
}

// reapZombies collects exited children without blocking. As PID 1, init
// inherits every orphan; the direct command has no PID namespace whose init
// would reap them.
func reapZombies() {
	for {
		var ws syscall.WaitStatus
		pid, err := syscall.Wait4(-1, &ws, syscall.WNOHANG, nil)
		if pid <= 0 || err != nil {
			return
		}
	}
}

type directExitError struct{ status syscall.WaitStatus }

func (e *directExitError) Error() string {
	if e.status.Signaled() {
		return "signal: " + e.status.Signal().String()
	}
	return "exit status " + strconv.Itoa(e.status.ExitStatus())
}

// directHelperCommand is init started again as the helper, in a new mount
// namespace and session; terminal: the console (stdin) becomes the
// controlling terminal.
func directHelperCommand(spec *os.File, terminal bool) *exec.Cmd {
	return &exec.Cmd{
		Path: "/proc/self/exe",
		Args: []string{directExecName},
		// The helper is short-lived and single-threaded work: one P and no
		// GC keep the Go runtime's start-up small on an emulated CPU.
		Env:        []string{"GOMAXPROCS=1", "GOGC=off"},
		Stdin:      os.Stdin,
		Stdout:     os.Stdout,
		Stderr:     os.Stderr,
		ExtraFiles: []*os.File{spec},
		SysProcAttr: &syscall.SysProcAttr{
			Cloneflags: syscall.CLONE_NEWNS,
			Setsid:     true,
			Setctty:    terminal,
			Ctty:       0,
		},
	}
}

// runDirectSpec runs the spec's process directly (see the top of the file)
// and waits for it. No other child of init may be waited for meanwhile: the
// wait reaps every child, orphans included.
func runDirectSpec(s runtimespec.Spec) error {
	run, err := newDirectRun(s)
	if err != nil {
		return err
	}
	runJSON, err := json.Marshal(run)
	if err != nil {
		return err
	}
	if s.Hostname != "" {
		if err := syscall.Sethostname([]byte(s.Hostname)); err != nil {
			return fmt.Errorf("direct: hostname: %w", err)
		}
	}
	cgroupDir, cgroupFD := directCgroup(s)
	if cgroupFD != nil {
		defer cgroupFD.Close()
		defer removeCgroup(cgroupDir)
	}

	start := func(terminal bool) (*exec.Cmd, *os.File, error) {
		r, w, err := os.Pipe()
		if err != nil {
			return nil, nil, err
		}
		cmd := directHelperCommand(r, terminal)
		if cgroupFD != nil {
			cmd.SysProcAttr.UseCgroupFD = true
			cmd.SysProcAttr.CgroupFD = int(cgroupFD.Fd())
		}
		err = cmd.Start()
		r.Close()
		if err != nil {
			w.Close()
			return nil, nil, err
		}
		return cmd, w, nil
	}
	terminal := s.Process.Terminal && isTerminal(os.Stdin)
	cmd, w, err := start(terminal)
	if err != nil && terminal {
		// E.g. the console is another session's controlling terminal.
		log.Printf("direct: console as controlling terminal: %v", err)
		cmd, w, err = start(false)
	}
	if err != nil {
		return fmt.Errorf("direct: starting: %w", err)
	}
	if _, err := w.Write(runJSON); err != nil {
		log.Printf("direct: passing the run: %v", err)
	}
	w.Close()

	pid := cmd.Process.Pid
	var status syscall.WaitStatus
	for {
		var ws syscall.WaitStatus
		wpid, err := syscall.Wait4(-1, &ws, 0, nil)
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		if err != nil {
			return fmt.Errorf("direct: wait: %w", err)
		}
		if wpid == pid {
			status = ws
			break
		}
	}
	cmd.Process.Release()
	if cgroupDir != "" {
		killCgroup(cgroupDir)
	} else {
		// Without a cgroup, the command's session is what is known.
		syscall.Kill(-pid, syscall.SIGKILL)
	}
	reapZombies()
	if status.Exited() && status.ExitStatus() == 0 {
		return nil
	}
	return &directExitError{status}
}
