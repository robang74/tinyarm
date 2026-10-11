package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"

	runtimespec "github.com/opencontainers/runtime-spec/specs-go"
	inittype "github.com/xlabos/layers-converter/assets/cmd/init/types"
)

// defaultSpecMounts are the mounts create-spec's spec has (containerd's
// defaults without /run), after patchSpec added cgroup2 and the info binds.
func defaultSpecMounts() []runtimespec.Mount {
	return []runtimespec.Mount{
		{Destination: "/proc", Type: "proc", Source: "proc", Options: []string{"nosuid", "noexec", "nodev"}},
		{Destination: "/dev", Type: "tmpfs", Source: "tmpfs", Options: []string{"nosuid", "strictatime", "mode=755", "size=65536k"}},
		{Destination: "/dev/pts", Type: "devpts", Source: "devpts", Options: []string{"nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620", "gid=5"}},
		{Destination: "/dev/shm", Type: "tmpfs", Source: "shm", Options: []string{"nosuid", "noexec", "nodev", "mode=1777", "size=65536k"}},
		{Destination: "/dev/mqueue", Type: "mqueue", Source: "mqueue", Options: []string{"nosuid", "noexec", "nodev"}},
		{Destination: "/sys", Type: "sysfs", Source: "sysfs", Options: []string{"nosuid", "noexec", "nodev", "ro"}},
		{Destination: "/sys/fs/cgroup", Type: "cgroup2", Source: "cgroup2", Options: []string{"nosuid", "noexec", "nodev"}},
		{Destination: "/src", Type: "bind", Source: "/mnt/wasi0/src", Options: []string{"bind"}},
		{Destination: "/workspace", Type: "bind", Source: "/mnt/wasi2", Options: []string{"bind"}},
		{Destination: "/opt/tools", Type: "none", Source: "/mnt/wasi1/tools", Options: []string{"rbind", "ro", "rprivate"}},
	}
}

func TestDirectMountPlanFollowsTheSpec(t *testing.T) {
	const root = "/run/rootfs"
	plan := directMountPlan(root, defaultSpecMounts())
	want := []directMount{
		{Source: "proc", Target: root + "/proc", FSType: "proc", Flags: syscall.MS_NOSUID | syscall.MS_NOEXEC | syscall.MS_NODEV},
		// The spec's /dev tmpfs is the VM's devtmpfs.
		{Source: "/dev", Target: root + "/dev", Flags: syscall.MS_BIND},
		{Source: "devpts", Target: root + "/dev/pts", FSType: "devpts", Flags: syscall.MS_NOSUID | syscall.MS_NOEXEC, Data: "newinstance,ptmxmode=0666,mode=0620,gid=5"},
		{Source: root + "/dev/pts/ptmx", Target: root + "/dev/ptmx", Flags: syscall.MS_BIND},
		{Source: "shm", Target: root + "/dev/shm", FSType: "tmpfs", Flags: syscall.MS_NOSUID | syscall.MS_NOEXEC | syscall.MS_NODEV, Data: "mode=1777,size=65536k"},
		{Source: "mqueue", Target: root + "/dev/mqueue", FSType: "mqueue", Flags: syscall.MS_NOSUID | syscall.MS_NOEXEC | syscall.MS_NODEV},
		{Source: "sysfs", Target: root + "/sys", FSType: "sysfs", Flags: syscall.MS_NOSUID | syscall.MS_NOEXEC | syscall.MS_NODEV | syscall.MS_RDONLY},
		{Source: "cgroup2", Target: root + "/sys/fs/cgroup", FSType: "cgroup2", Flags: syscall.MS_NOSUID | syscall.MS_NOEXEC | syscall.MS_NODEV},
		{Source: "/mnt/wasi0/src", Target: root + "/src", Flags: syscall.MS_BIND},
		{Source: "/mnt/wasi2", Target: root + "/workspace", Flags: syscall.MS_BIND},
		// A read-only rbind: bind first, remount read-only after.
		{Source: "/mnt/wasi1/tools", Target: root + "/opt/tools", Flags: syscall.MS_BIND | syscall.MS_REC, RemountRO: true},
	}
	if !slices.Equal(plan, want) {
		t.Fatalf("plan:\n%s\nwant:\n%s", formatPlan(plan), formatPlan(want))
	}
}

func TestDirectMountPlanDevptsIsAPrivateInstance(t *testing.T) {
	// Whatever the spec's devpts options, the instance is private (a shared
	// one would show init's ptys and depend on init's /dev/pts) and ptmx
	// usable by everyone.
	plan := directMountPlan("/r", []runtimespec.Mount{
		{Destination: "/dev", Type: "tmpfs", Source: "tmpfs"},
		{Destination: "/dev/pts", Type: "devpts", Source: "devpts", Options: []string{"nosuid", "mode=0600"}},
	})
	pts := findMount(t, plan, "/r/dev/pts")
	opts := strings.Split(pts.Data, ",")
	for _, o := range []string{"newinstance", "ptmxmode=0666", "mode=0620", "gid=5"} {
		if !slices.Contains(opts, o) {
			t.Errorf("devpts data %q lacks %s", pts.Data, o)
		}
	}
	ptmx := findMount(t, plan, "/r/dev/ptmx")
	if ptmx.Source != "/r/dev/pts/ptmx" || ptmx.Flags != syscall.MS_BIND {
		t.Errorf("/dev/ptmx = %+v, want a bind of the instance's ptmx", ptmx)
	}
	if indexOf(plan, "/r/dev/ptmx") != indexOf(plan, "/r/dev/pts")+1 {
		t.Errorf("/dev/ptmx is not bound right after devpts:\n%s", formatPlan(plan))
	}
}

func TestDirectMountPlanAddsMissingDevMounts(t *testing.T) {
	plan := directMountPlan("/r", []runtimespec.Mount{
		{Destination: "/proc", Type: "proc", Source: "proc"},
		{Destination: "/dev", Type: "tmpfs", Source: "tmpfs"},
		{Destination: "/sys", Type: "sysfs", Source: "sysfs", Options: []string{"ro"}},
	})
	var targets []string
	for _, m := range plan {
		targets = append(targets, m.Target)
	}
	want := []string{"/r/proc", "/r/dev", "/r/dev/pts", "/r/dev/ptmx", "/r/dev/shm", "/r/dev/mqueue", "/r/sys"}
	if !slices.Equal(targets, want) {
		t.Fatalf("targets = %q, want %q", targets, want)
	}
	if pts := findMount(t, plan, "/r/dev/pts"); pts.FSType != "devpts" || pts.Data != directDevptsData {
		t.Errorf("devpts = %+v", pts)
	}
	if mq := findMount(t, plan, "/r/dev/mqueue"); !mq.Optional {
		t.Errorf("mqueue must be optional (kernels without POSIX mqueues): %+v", mq)
	}
}

func TestDirectMountPlanWithoutDevInTheSpec(t *testing.T) {
	plan := directMountPlan("/r", []runtimespec.Mount{
		{Destination: "/proc", Type: "proc", Source: "proc"},
	})
	if len(plan) < 2 || plan[0].Target != "/r/dev" || plan[0].Source != "/dev" || plan[0].Flags != syscall.MS_BIND {
		t.Fatalf("plan does not start with the VM's /dev:\n%s", formatPlan(plan))
	}
	findMount(t, plan, "/r/dev/pts")
	findMount(t, plan, "/r/proc")
}

func TestDirectMountPlanDropsPropagationOptions(t *testing.T) {
	plan := directMountPlan("/r", []runtimespec.Mount{
		{Destination: "/data", Type: "tmpfs", Source: "tmpfs", Options: []string{"rshared", "size=1m", "nodev"}},
	})
	m := findMount(t, plan, "/r/data")
	if m.Data != "size=1m" || m.Flags != syscall.MS_NODEV {
		t.Errorf("mount = %+v", m)
	}
}

func TestDirectMountPlanCleansDestinations(t *testing.T) {
	plan := directMountPlan("/r", []runtimespec.Mount{
		{Destination: "home/../../etc/x", Type: "bind", Source: "/src"},
		{Destination: "", Type: "bind", Source: "/ignored"},
	})
	if m := plan[len(plan)-1]; m.Target != "/r/etc/x" {
		t.Errorf("target = %q, want it under the root", m.Target)
	}
	for _, m := range plan {
		if m.Source == "/ignored" {
			t.Errorf("a mount without destination was kept: %+v", m)
		}
	}
}

func TestMkdirMountTargetBindOfAFile(t *testing.T) {
	dir := t.TempDir()
	src := filepath.Join(dir, "resolv.conf")
	if err := os.WriteFile(src, []byte("nameserver 10.0.2.3\n"), 0644); err != nil {
		t.Fatal(err)
	}
	m := directMount{Source: src, Target: filepath.Join(dir, "root/etc/resolv.conf"), Flags: syscall.MS_BIND}
	if err := mkdirMountTarget(m); err != nil {
		t.Fatal(err)
	}
	if fi, err := os.Stat(m.Target); err != nil || !fi.Mode().IsRegular() {
		t.Fatalf("target = %v, %v; want a file", fi, err)
	}
	d := directMount{Source: dir, Target: filepath.Join(dir, "root/mnt/share"), Flags: syscall.MS_BIND}
	if err := mkdirMountTarget(d); err != nil {
		t.Fatal(err)
	}
	if fi, err := os.Stat(d.Target); err != nil || !fi.IsDir() {
		t.Fatalf("target = %v, %v; want a directory", fi, err)
	}
	// Again (an existing mount point) is fine.
	if err := mkdirMountTarget(d); err != nil {
		t.Fatal(err)
	}
}

func TestLookPathIn(t *testing.T) {
	root := t.TempDir()
	for _, f := range []struct {
		path string
		mode os.FileMode
	}{
		{"usr/bin/tool", 0755},
		{"usr/local/bin/notexec", 0644},
		{"bin/notexec", 0755},
	} {
		p := filepath.Join(root, f.path)
		if err := os.MkdirAll(filepath.Dir(p), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte("#!/bin/sh\n"), f.mode); err != nil {
			t.Fatal(err)
		}
	}
	env := []string{"PATH=/usr/local/bin:/usr/bin:/bin"}
	for _, tc := range []struct{ file, want string }{
		{"tool", "/usr/bin/tool"},
		// Not executable in the first PATH entry: keep looking.
		{"notexec", "/bin/notexec"},
		// Paths with a slash are not searched.
		{"/opt/x", "/opt/x"},
		{"./x", "./x"},
	} {
		got, err := lookPathIn(root, tc.file, env)
		if err != nil || got != tc.want {
			t.Errorf("lookPathIn(%q) = %q, %v; want %q", tc.file, got, err, tc.want)
		}
	}
	if _, err := lookPathIn(root, "missing", env); err == nil {
		t.Error("found a missing executable")
	}
	// Without PATH in env, the default PATH is searched.
	if got, err := lookPathIn(root, "tool", nil); err != nil || got != "/usr/bin/tool" {
		t.Errorf("default PATH: %q, %v", got, err)
	}
}

func TestDirectEnvHomeFromPasswd(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "etc"), 0755); err != nil {
		t.Fatal(err)
	}
	passwd := "root:x:0:0:root:/root:/bin/sh\nuser:x:1000:1000::/home/user:/bin/bash\nnohome:x:1001:1001:::/bin/sh\n"
	if err := os.WriteFile(filepath.Join(root, "etc/passwd"), []byte(passwd), 0644); err != nil {
		t.Fatal(err)
	}
	p := &runtimespec.Process{Env: []string{"PATH=/bin"}}
	for uid, want := range map[uint32]string{0: "/root", 1000: "/home/user", 1001: "/", 4242: "/"} {
		p.User.UID = uid
		env := directEnv(root, p)
		if !slices.Contains(env, "HOME="+want) {
			t.Errorf("uid %d: env = %q, want HOME=%s", uid, env, want)
		}
	}
	p.Env = []string{"HOME=/custom"}
	p.User.UID = 1000
	if env := directEnv(root, p); !slices.Equal(env, []string{"HOME=/custom"}) {
		t.Errorf("the spec's HOME was replaced: %q", env)
	}
	if !slices.Equal(p.Env, []string{"HOME=/custom"}) {
		t.Errorf("directEnv changed the spec: %q", p.Env)
	}
}

func TestNewDirectRun(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "etc"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "etc/passwd"), []byte("user:x:1000:1000::/home/user:/bin/sh\n"), 0644); err != nil {
		t.Fatal(err)
	}
	umask := uint32(022)
	s := runtimespec.Spec{
		Root: &runtimespec.Root{Path: root + "/"},
		Process: &runtimespec.Process{
			Args:    []string{"sh", "-l"},
			Env:     []string{"PATH=/bin"},
			User:    runtimespec.User{UID: 1000, GID: 1000, AdditionalGids: []uint32{5, 10}, Umask: &umask},
			Rlimits: []runtimespec.POSIXRlimit{{Type: "RLIMIT_NOFILE", Hard: 1024, Soft: 1024}},
		},
		Mounts: defaultSpecMounts(),
	}
	run, err := newDirectRun(s)
	if err != nil {
		t.Fatal(err)
	}
	if run.Root != root || run.Cwd != "/" || run.UID != 1000 || run.GID != 1000 ||
		!slices.Equal(run.Groups, []uint32{5, 10}) || run.Umask == nil || *run.Umask != 022 ||
		!slices.Equal(run.Args, []string{"sh", "-l"}) || len(run.Rlimits) != 1 {
		t.Errorf("run = %+v", run)
	}
	if !slices.Equal(run.Env, []string{"PATH=/bin", "HOME=/home/user"}) {
		t.Errorf("env = %q", run.Env)
	}
	if !slices.Equal(run.Mounts, directMountPlan(root, s.Mounts)) {
		t.Errorf("mounts are not the plan")
	}
	// What the helper decodes is what init prepared.
	d, err := json.Marshal(run)
	if err != nil {
		t.Fatal(err)
	}
	var back directRun
	if err := json.Unmarshal(d, &back); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(back.Mounts, run.Mounts) || !slices.Equal(back.Env, run.Env) || *back.Umask != 022 {
		t.Errorf("round trip: %+v", back)
	}
	if _, err := newDirectRun(runtimespec.Spec{Root: &runtimespec.Root{Path: root}}); err == nil {
		t.Error("a spec without a process was accepted")
	}
}

func TestSetRlimitsRejectsUnknown(t *testing.T) {
	if err := setRlimits([]runtimespec.POSIXRlimit{{Type: "RLIMIT_BOGUS", Hard: 1, Soft: 1}}); err == nil {
		t.Fatal("an unknown rlimit was accepted")
	}
	if len(rlimitResources) != 16 {
		t.Errorf("rlimit table has %d entries, want 16", len(rlimitResources))
	}
}

func TestDirectCgroupDir(t *testing.T) {
	for _, tc := range []struct {
		linux *runtimespec.Linux
		want  string
	}{
		{nil, "/sys/fs/cgroup/tinyarm-direct"},
		{&runtimespec.Linux{}, "/sys/fs/cgroup/tinyarm-direct"},
		{&runtimespec.Linux{CgroupsPath: "/default"}, "/sys/fs/cgroup/default"},
		{&runtimespec.Linux{CgroupsPath: "/../../etc"}, "/sys/fs/cgroup/etc"},
		// systemd-style "slice:prefix:name" paths are not plain paths.
		{&runtimespec.Linux{CgroupsPath: "system.slice:runc:x"}, "/sys/fs/cgroup/tinyarm-direct"},
		{&runtimespec.Linux{CgroupsPath: "/"}, "/sys/fs/cgroup/tinyarm-direct"},
	} {
		if got := directCgroupDir(runtimespec.Spec{Linux: tc.linux}); got != tc.want {
			t.Errorf("cgroupsPath %+v: %q, want %q", tc.linux, got, tc.want)
		}
	}
}

func TestUseDirect(t *testing.T) {
	for _, tc := range []struct {
		cfgDirect, infoDirect, want bool
	}{
		{false, false, false},
		{false, true, true},
		// A pack built without runc runs directly whatever the host asks.
		{true, false, true},
		{true, true, true},
	} {
		if got := useDirect(inittype.BootConfig{Direct: tc.cfgDirect}, runtimeFlags{direct: tc.infoDirect}); got != tc.want {
			t.Errorf("useDirect(cfg %t, info %t) = %t", tc.cfgDirect, tc.infoDirect, got)
		}
	}
}

func TestBootConfigDirectJSON(t *testing.T) {
	var cfg inittype.BootConfig
	if err := json.Unmarshal([]byte(`{"direct": true, "cmd": null}`), &cfg); err != nil {
		t.Fatal(err)
	}
	if !cfg.Direct || len(cfg.Cmd) != 0 {
		t.Fatalf("cfg = %+v", cfg)
	}
	// Runc builds leave the field out.
	d, err := json.Marshal(inittype.BootConfig{})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(d), "direct") {
		t.Errorf("a runc build's config mentions direct: %s", d)
	}
}

func TestParseInfoDirect(t *testing.T) {
	if !parseInfo([]byte("d: 1\nc: true\n")).direct {
		t.Error(`"d: 1" does not ask for direct`)
	}
	if parseInfo([]byte("d: 0\n")).direct {
		t.Error(`"d: 0" asks for direct`)
	}
}

func TestValidateDirectSpec(t *testing.T) {
	if err := validateDirectSpec(runtimespec.Spec{Process: &runtimespec.Process{Args: []string{"sh"}}}); err == nil {
		t.Error("a spec without root passed")
	}
	if err := validateDirectSpec(runtimespec.Spec{Root: &runtimespec.Root{Path: "/run/rootfs"}, Process: &runtimespec.Process{}}); err == nil {
		t.Error("a spec without args passed")
	}
	if err := validateDirectSpec(runtimespec.Spec{Root: &runtimespec.Root{Path: "/run/rootfs"}, Process: &runtimespec.Process{Args: []string{"sh"}}}); err != nil {
		t.Error(err)
	}
}

func TestDirectHelperCommand(t *testing.T) {
	cmd := directHelperCommand(os.Stdin, true)
	if cmd.Args[0] != directExecName || cmd.Path != "/proc/self/exe" {
		t.Errorf("helper = %s %q", cmd.Path, cmd.Args)
	}
	a := cmd.SysProcAttr
	if a.Cloneflags&syscall.CLONE_NEWNS == 0 || !a.Setsid || !a.Setctty || a.Ctty != 0 {
		t.Errorf("helper attrs = %+v", a)
	}
	// The run is fd 3 in the helper.
	if len(cmd.ExtraFiles) != 1 || directRunFD != 3 {
		t.Errorf("extra files = %d", len(cmd.ExtraFiles))
	}
	if directHelperCommand(os.Stdin, false).SysProcAttr.Setctty {
		t.Error("Setctty without a terminal")
	}
}

func findMount(t *testing.T, plan []directMount, target string) directMount {
	t.Helper()
	i := indexOf(plan, target)
	if i < 0 {
		t.Fatalf("no mount on %s in\n%s", target, formatPlan(plan))
	}
	return plan[i]
}

func indexOf(plan []directMount, target string) int {
	for i, m := range plan {
		if m.Target == target {
			return i
		}
	}
	return -1
}

func formatPlan(plan []directMount) string {
	var b strings.Builder
	for _, m := range plan {
		b.WriteString("  ")
		b.WriteString(strings.TrimSpace(strings.ReplaceAll(fmtMount(m), "\n", " ")))
		b.WriteByte('\n')
	}
	return b.String()
}

func fmtMount(m directMount) string {
	d, _ := json.Marshal(map[string]any{
		"source": m.Source, "target": m.Target, "fstype": m.FSType,
		"flags": m.Flags, "data": m.Data, "ro": m.RemountRO, "optional": m.Optional,
	})
	return string(d)
}

func TestMain(m *testing.M) {
	// runDirectSpec starts /proc/self/exe as the helper: here, the test
	// binary.
	if filepath.Base(os.Args[0]) == directExecName && os.Getpid() != 1 {
		err := directExecMain()
		os.Stderr.WriteString("direct helper: " + err.Error() + "\n")
		os.Exit(127)
	}
	os.Exit(m.Run())
}

// TestRunDirectSpecInARootfs runs commands through the whole direct path
// (helper, mount namespace, mounts, pivot_root, user switch) in the rootfs
// named by TINYARM_DIRECT_ROOTFS, an Alpine tree with bubblewrap, sudo
// (user "user" with NOPASSWD) and util-linux's script and unshare, such as
// the microterm image. It needs root on Linux, e.g. a privileged container:
//
//	docker run --privileged -v $PWD:/src -v /path/to/rootfs:/rootfs -w /src \
//	    -e TINYARM_DIRECT_ROOTFS=/rootfs golang go test ./cmd/init -run InARootfs
func TestRunDirectSpecInARootfs(t *testing.T) {
	root := os.Getenv("TINYARM_DIRECT_ROOTFS")
	if root == "" || os.Getuid() != 0 {
		t.Skip("set TINYARM_DIRECT_ROOTFS and run as root")
	}
	out := filepath.Join(root, "tmp", "direct-test.out")
	os.Remove(out)
	script := `exec >/tmp/direct-test.out 2>&1
set -x
# A fresh, unmasked /proc and a root that is not a chroot.
grep -q ' /proc proc ' /proc/self/mounts || exit 11
! grep -q ' /proc/[a-z]' /proc/self/mounts || exit 12
grep -q ' /dev/pts devpts .*ptmxmode=666' /proc/self/mounts || exit 13
test -c /dev/ptmx || exit 14
unshare -U true || exit 20
su user -c 'bwrap --unshare-user --unshare-pid --ro-bind / / --proc /proc true' || exit 21
su user -c "script -qec 'sudo -n true' /dev/null" || exit 22
su user -c "script -qec 'sudo -n id -u' /dev/null" | grep -q '^0' || exit 23
# Left behind on purpose, in its own session: killed when the run ends.
setsid sleep 3127 </dev/null >/dev/null 2>&1 &
echo DIRECT_OK
`
	s := runtimespec.Spec{
		Root:     &runtimespec.Root{Path: root},
		Hostname: "",
		Process: &runtimespec.Process{
			Args: []string{"sh", "-c", script},
			Env:  []string{"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"},
			Cwd:  "/",
		},
	}
	for _, m := range defaultSpecMounts() {
		if !strings.HasPrefix(m.Source, "/mnt/") {
			s.Mounts = append(s.Mounts, m)
		}
	}
	// Twice: each run builds its root in a fresh namespace, so nothing from
	// the first gets in the way of the second.
	for i := 0; i < 2; i++ {
		err := runDirectSpec(s)
		log, _ := os.ReadFile(out)
		if err != nil || !strings.Contains(string(log), "DIRECT_OK") {
			t.Fatalf("run %d: %v\n%s", i, err, log)
		}
	}
	procs, _ := filepath.Glob("/proc/[0-9]*/cmdline")
	for _, p := range procs {
		if cmdline, _ := os.ReadFile(p); strings.Contains(string(cmdline), "3127") {
			t.Errorf("a process the command left behind survived: %s %q", p, cmdline)
		}
	}
	if runs, _ := filepath.Glob(filepath.Join(directCgroupDir(s), "[0-9]*")); len(runs) != 0 {
		t.Errorf("run cgroups left: %q", runs)
	}
	mounts, _ := os.ReadFile("/proc/self/mounts")
	if strings.Contains(string(mounts), filepath.Join(root, "dev/pts")) {
		t.Errorf("the direct path's mounts leaked into the caller's namespace:\n%s", mounts)
	}
}
