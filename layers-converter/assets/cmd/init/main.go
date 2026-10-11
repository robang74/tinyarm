package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	mathrand "math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"unsafe"

	imagespec "github.com/opencontainers/image-spec/specs-go/v1"
	runtimespec "github.com/opencontainers/runtime-spec/specs-go"
	inittype "github.com/xlabos/layers-converter/assets/cmd/init/types"
)

const (
	// initConfigPath is path to the config file used by this init process.
	initConfigPath = "/oci/initconfig.json"

	// TinyARM exposes host filesystems to the guest using these 9p tags.
	rootFSTag      = "wasi0"
	packFSTag      = "wasi1"
	workspaceFSTag = "wasi2"
	tinyARM9PMSize = "512000"
)

func main() {
	if err := doInit(); err != nil {
		panic(err)
	}
}

func doInit() error {
	os.Setenv("PATH", "/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin")
	os.Setenv("HOME", "/root")
	os.Setenv("TERM", "xterm-256color")
	os.Setenv("COLORTERM", "truecolor")
	qemuMode := os.Getenv("QEMU_MODE") == "1"

	cfgD, err := os.ReadFile(initConfigPath)
	if err != nil {
		return fmt.Errorf("cannot read boot config: %w", err)
	}
	var cfg inittype.BootConfig
	if err := json.Unmarshal(cfgD, &cfg); err != nil {
		return fmt.Errorf("cannot parse boot config: %w", err)
	}
	if !qemuMode {
		if stdinInfo, statErr := os.Stdin.Stat(); statErr == nil && (stdinInfo.Mode()&os.ModeCharDevice) != 0 {
			scmd := exec.Command("stty", "-echo")
			scmd.Stdin = os.Stdin
			_ = scmd.Run()
		}
	}
	if cfg.Debug || cfg.DebugInit {
		log.SetOutput(os.Stdout)
	} else {
		log.SetOutput(io.Discard)
	}
	var imageConfig imagespec.Image
	var externalBundle bool
	workspaceTagMounted := false
	if cfg.Container.ExternalBundle {
		externalBundle = true
	} else {
		imageD, err := os.ReadFile(cfg.Container.ImageConfigPath)
		if err != nil {
			return err
		}
		if err := json.Unmarshal(imageD, &imageConfig); err != nil {
			return err
		}
	}

	if err := mountAll(cfg.Mounts); err != nil {
		return err
	}

	for _, tag := range []string{rootFSTag, packFSTag, workspaceFSTag} {
		dst := filepath.Join("/mnt", tag)
		if err := os.Mkdir(dst, 0777); err != nil {
			return err
		}
		mountData := tinyARM9PMountData()
		log.Printf("mounting %q to %q\n", tag, dst)
		if err := syscall.Mount(tag, dst, "9p", 0, mountData); err != nil {
			if tag == workspaceFSTag {
				log.Printf("failed optional workspace mount %q: %v\n", tag, err)
				continue
			}
			return fmt.Errorf("failed mounting %q: %w", tag, err)
		}
		if tag == workspaceFSTag {
			workspaceTagMounted = true
		}
	}

	var s runtimespec.Spec
	if !externalBundle {
		specD, err := os.ReadFile(cfg.Container.RuntimeConfigPath)
		if err != nil {
			return err
		}
		if err := json.Unmarshal(specD, &s); err != nil {
			return err
		}
	}
	for _, cmd := range cfg.CmdPreRun {
		log.Printf("executing(pre-run): %+v\n", cmd)
		c := exec.Command(cmd[0], cmd[1:]...)
		c.Stdout = log.Writer()
		c.Stderr = log.Writer()
		if err := c.Run(); err != nil {
			return fmt.Errorf("failed to pre-run %v: %w", cmd, err)
		}
	}

	if cfg.Debug {
		log.SetOutput(os.Stdout)
	} else {
		log.SetOutput(io.Discard)
	}

	// Each round waits for the host, reads the info record and runs its
	// command. A round whose info carries "r: 1" (a warm-up, e.g. before the
	// host saves a machine snapshot) returns to the handshake afterwards;
	// otherwise the machine powers off. One-time setup runs in the first round.
	baseSpec := s
	for round := 0; ; round++ {
		again, err := runRound(cfg, baseSpec, imageConfig, qemuMode, externalBundle, workspaceTagMounted, round == 0)
		if err != nil || !again {
			teardownDataDisk()
			if perr := syscall.Reboot(syscall.LINUX_REBOOT_CMD_POWER_OFF); perr != nil {
				return fmt.Errorf("failed running poweroff: %w", perr)
			}
			return err
		}
	}
}

func runRound(cfg inittype.BootConfig, s runtimespec.Spec, imageConfig imagespec.Image, qemuMode, externalBundle, workspaceTagMounted, first bool) (bool, error) {
	fmt.Print("==========")
	if qemuMode {
		fmt.Print("\n")
	} else {
		if err := waitForResumeSignal(); err != nil {
			return false, err
		}
	}

	infoD, err := os.ReadFile(filepath.Join("/mnt", packFSTag, "info"))
	if err != nil {
		return false, err
	}
	log.Printf("INFO:\n%s\n", string(infoD))
	info := parseInfo(infoD)
	if qemuMode {
		info = applyQEMUTerminalDefaults(info)
	}
	if workspaceTagMounted {
		dropWasi0WorkspaceMount(&info)
	}
	if !first {
		// Bundles and post-mounts were set up by the first round. A warm
		// snapshot is saved after warm-up rounds, which have no networking
		// and leave the data disk alone, so a later round may be the first
		// to need them.
		if err := setupNetwork(cfg, info); err != nil {
			return false, err
		}
		setupDataDiskOnce(cfg, info)
		return runContainer(cfg, s, imageConfig, info, qemuMode, workspaceTagMounted, false)
	}

	if err := bringUpLoopback(info.withNet); err != nil {
		return false, err
	}
	if err := setupNetwork(cfg, info); err != nil {
		return false, err
	}

	if externalBundle {
		if info.bundle == "" {
			return false, fmt.Errorf("neither of embedded image nor external bundle is provided")
		}
		if !info.withNet {
			return false, fmt.Errorf("networking must be enabled")
		}

		// mount bundle
		addr, ok := strings.CutPrefix(info.bundle, "9p=")
		if !ok {
			return false, fmt.Errorf("unsupported external bundle %q", info.bundle)
		}

		bundle9pPath := "/run/9pbundle"
		bundle9pSpecPath := filepath.Join(bundle9pPath, "config", "config.json")
		bundle9pImageConfigPath := filepath.Join(bundle9pPath, "config", "imageconfig.json")

		if err := os.MkdirAll(bundle9pPath, os.FileMode(0755)); err != nil {
			return false, fmt.Errorf("failed to create %q: %w", bundle9pPath, err)
		}
		if err := syscall.Mount(addr, bundle9pPath, "9p", 0, "trans=tcp,version=9p2000.L,msize=5000000,port=80,cache=loose,ro"); err != nil {
			return false, fmt.Errorf("failed mounting oci %v", err)
		}

		// make bundle usable
		// TODO: ovrelay mount /run/bundle/rootfs directly to /run/rootfs
		if cfg.Container.ImageRootfsPath == "" {
			return false, fmt.Errorf("specify image rootfs path")
		}
		if err := os.MkdirAll(cfg.Container.ImageRootfsPath, os.FileMode(0755)); err != nil {
			return false, fmt.Errorf("failed to create %q: %w", cfg.Container.ImageRootfsPath, err)
		}
		if err := syscall.Mount(filepath.Join(bundle9pPath, "rootfs"), cfg.Container.ImageRootfsPath, "", syscall.MS_BIND, ""); err != nil {
			return false, fmt.Errorf("cannot bind mount 9p rootfs to %q: %w", cfg.Container.ImageRootfsPath, err)
		}

		// parse config
		f, err := os.Open(bundle9pSpecPath)
		if err != nil {
			return false, fmt.Errorf("failed to open spec file: %v", err)
		}
		if err := json.NewDecoder(f).Decode(&s); err != nil {
			return false, err
		}
		f.Close()
		f, err = os.Open(bundle9pImageConfigPath)
		if err != nil {
			return false, fmt.Errorf("failed to open image config file: %v", err)
		}
		if err := json.NewDecoder(f).Decode(&imageConfig); err != nil {
			return false, err
		}
		f.Close()
	}

	if err := mountAll(cfg.PostMounts); err != nil {
		return false, err
	}
	setupDataDiskOnce(cfg, info)
	return runContainer(cfg, s, imageConfig, info, qemuMode, workspaceTagMounted, true)
}

func runContainer(cfg inittype.BootConfig, s runtimespec.Spec, imageConfig imagespec.Image, info runtimeFlags, qemuMode, workspaceTagMounted, first bool) (bool, error) {
	// The base spec is shared between rounds; patch a copy.
	s.Mounts = append([]runtimespec.Mount(nil), s.Mounts...)
	if s.Process != nil {
		process := *s.Process
		process.Env = append([]string(nil), process.Env...)
		s.Process = &process
	}
	if workspaceTagMounted {
		const workspaceDst = "/run/rootfs/workspace"
		if err := os.MkdirAll(workspaceDst, 0777); err != nil {
			log.Printf("failed creating %q: %v\n", workspaceDst, err)
		} else {
			info.mounts = append(info.mounts, runtimespec.Mount{
				Type:        "bind",
				Source:      filepath.Join("/mnt", workspaceFSTag),
				Destination: "/workspace",
				Options:     []string{"bind"},
			})
		}
	}

	s = patchSpec(s, info, imageConfig)
	log.Printf("Running: %+v\n", s.Process.Args)
	sd, err := json.Marshal(s)
	if err != nil {
		return false, err
	}
	if err := os.WriteFile(filepath.Join(cfg.Container.BundlePath, "config.json"), sd, 0600); err != nil {
		return false, err
	}
	if err := bindNetworkFiles(info); err != nil {
		return false, err
	}
	if !first {
		return runCommands(cfg, s, info, qemuMode)
	}

	// FIXME: current "injectRandomEntropy" tries to get entropy from crypto/rand,
	// but it's wired to /dev/random. Need to pass through a real rng source via VirtIO instead.
	//
	// log.Printf("injecting random entropy to /dev/random")
	// if err := injectRandomEntropy(); err != nil {
	// 	fmt.Printf("[ERR] failed to inject random entropy: %v\n", err)
	// }

	log.Printf("injecting random entropy to /dev/random")
	if err := injectUnsafeRandomEntropy(); err != nil {
		log.Printf("[ERR] failed to inject random entropy: %v\n", err)
	}
	return runCommands(cfg, s, info, qemuMode)
}

var (
	networkUp         bool
	networkFilesBound bool
)

// setupNetwork configures eth0 and runs DHCP, once, in the first round whose
// info asks for networking.
func setupNetwork(cfg inittype.BootConfig, info runtimeFlags) error {
	if !info.withNet || networkUp {
		return nil
	}
	if info.mac != "" {
		if o, err := exec.Command("ip", "link", "set", "dev", "eth0", "down").CombinedOutput(); err != nil {
			return fmt.Errorf("failed eth0 down: %v: %w", string(o), err)
		}
		if o, err := exec.Command("ip", "link", "set", "dev", "eth0", "address", info.mac).CombinedOutput(); err != nil {
			return fmt.Errorf("failed change mac address of eth0: %v: %w", string(o), err)
		}
	}
	if o, err := exec.Command("ip", "link", "set", "dev", "eth0", "up").CombinedOutput(); err != nil {
		return fmt.Errorf("failed eth0 up: %v: %w", string(o), err)
	}
	if o, err := exec.Command("udhcpc", "-i", "eth0").CombinedOutput(); err != nil {
		return fmt.Errorf("failed udhcpc: %w", err)
	} else if cfg.Debug {
		o2, _ := exec.Command("ip", "a").CombinedOutput()
		log.Printf("finished udhcpc: %s\n %s\n", string(o), string(o2))
	}
	networkUp = true
	return nil
}

// bindNetworkFiles shows the guest's DHCP-written /etc/hosts and
// /etc/resolv.conf to the container, once networking is up.
func bindNetworkFiles(info runtimeFlags) error {
	if !info.withNet || networkFilesBound {
		return nil
	}
	for _, f := range []string{"/etc/hosts", "/etc/resolv.conf"} {
		if err := syscall.Mount(f, filepath.Join("/run/rootfs", f), "", syscall.MS_BIND, ""); err != nil {
			return fmt.Errorf("cannot mount %q: %w", f, err)
		}
	}
	networkFilesBound = true
	return nil
}

var dataDiskSetUpTried bool

// setupDataDiskOnce mounts the data disk in the first round that is not a
// warm-up. Warm-up rounds run before a warm snapshot is saved; the disk must
// not be mounted in the saved machine, since it changes between resumes.
func setupDataDiskOnce(cfg inittype.BootConfig, info runtimeFlags) {
	if info.again || dataDiskSetUpTried {
		return
	}
	dataDiskSetUpTried = true
	if err := setupDataDisk(cfg.Container.ImageRootfsPath); err != nil {
		// Keep booting: the guest still works, only /home is not persistent.
		fmt.Fprintf(os.Stderr, "init: data disk: %v\n", err)
	}
}

func runCommands(cfg inittype.BootConfig, s runtimespec.Spec, info runtimeFlags, qemuMode bool) (bool, error) {
	if qemuMode {
		if err := runStty("sane"); err != nil {
			log.Printf("failed to reset tty: %v\n", err)
		}
	}

	if info.direct {
		// No container runtime: chroot into the image rootfs with the spec's
		// bind mounts. The VM is the isolation boundary; this skips runc's
		// namespace and cgroup setup, the bulk of a short command's run.
		log.Printf("executing directly: %+v\n", s.Process.Args)
		err := runDirectSpec(s)
		if err == nil && info.again {
			return true, nil
		}
		return false, err
	}

	var lastErr error
	for _, cmd := range cfg.Cmd {
		log.Printf("executing: %+v\n", cmd)
		c := exec.Command(cmd[0], cmd[1:]...)
		c.Stdin = os.Stdin
		c.Stdout = os.Stdout
		c.Stderr = os.Stderr
		// TODO: signal?
		if err := c.Run(); err != nil {
			lastErr = fmt.Errorf("failed to run %v: %w", cmd, err)
			log.Printf("%v\n", lastErr)
			if isRuncCommand(cmd) {
				log.Printf("falling back to direct chroot execution\n")
				if directErr := runDirectSpec(s); directErr != nil {
					log.Printf("direct chroot execution failed: %v\n", directErr)
				} else {
					lastErr = nil
				}
			}
			break
		}
		log.Printf("finished: %+v\n", cmd)
	}
	if info.again && lastErr == nil {
		return true, nil
	}
	return false, lastErr
}

func tinyARM9PMountData() string {
	msize := tinyARM9PMSize
	if override := strings.TrimSpace(os.Getenv("TINYARM_9P_MSIZE")); override != "" {
		if parsed, err := strconv.Atoi(override); err == nil && parsed >= 8192 {
			msize = strconv.Itoa(parsed)
		} else {
			log.Printf("ignoring invalid TINYARM_9P_MSIZE=%q", override)
		}
	}
	mountData := fmt.Sprintf("trans=virtio,version=9p2000.L,msize=%s", msize)
	if extra := tinyARM9PExtraMountOptions(); extra != "" {
		mountData += "," + extra
	}
	return mountData
}

func tinyARM9PExtraMountOptions() string {
	extra := strings.Trim(strings.TrimSpace(os.Getenv("TINYARM_9P_EXTRA_OPTS")), ",")
	if extra == "" {
		return ""
	}
	if strings.ContainsAny(extra, " \t\r\n") {
		log.Printf("ignoring invalid TINYARM_9P_EXTRA_OPTS=%q", extra)
		return ""
	}
	return extra
}

func runStty(args ...string) error {
	cmd := exec.Command("stty", args...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = log.Writer()
	cmd.Stderr = log.Writer()
	return cmd.Run()
}

func isRuncCommand(cmd []string) bool {
	return len(cmd) > 0 && filepath.Base(cmd[0]) == "runc"
}

func runDirectSpec(s runtimespec.Spec) error {
	if s.Root == nil || s.Root.Path == "" {
		return fmt.Errorf("spec root path is empty")
	}
	if s.Process == nil || len(s.Process.Args) == 0 {
		return fmt.Errorf("spec process args are empty")
	}
	if err := prepareDirectChrootMounts(s.Root.Path, s.Mounts); err != nil {
		return err
	}
	c := exec.Command(s.Process.Args[0], s.Process.Args[1:]...)
	c.Stdin = os.Stdin
	c.Stdout = os.Stdout
	c.Stderr = os.Stderr
	c.Env = s.Process.Env
	c.Dir = s.Process.Cwd
	if c.Dir == "" {
		c.Dir = "/"
	}
	c.SysProcAttr = &syscall.SysProcAttr{Chroot: s.Root.Path}
	return c.Run()
}

func prepareDirectChrootMounts(root string, mounts []runtimespec.Mount) error {
	for _, mount := range []struct {
		src string
		dst string
	}{
		{src: "/dev", dst: "dev"},
		{src: "/proc", dst: "proc"},
		{src: "/sys", dst: "sys"},
	} {
		dst := filepath.Join(root, mount.dst)
		if err := os.MkdirAll(dst, 0755); err != nil {
			return fmt.Errorf("failed creating direct chroot mount %q: %w", dst, err)
		}
		if err := syscall.Mount(mount.src, dst, "", syscall.MS_BIND|syscall.MS_REC, ""); err != nil && err != syscall.EBUSY {
			return fmt.Errorf("failed bind mounting %q to %q: %w", mount.src, dst, err)
		}
	}
	for _, mount := range mounts {
		if mount.Type != "bind" || mount.Source == "" || mount.Destination == "" {
			continue
		}
		dst := filepath.Join(root, strings.TrimPrefix(mount.Destination, "/"))
		if err := os.MkdirAll(dst, 0755); err != nil {
			return fmt.Errorf("failed creating direct chroot spec mount %q: %w", dst, err)
		}
		if err := syscall.Mount(mount.Source, dst, "", syscall.MS_BIND|syscall.MS_REC, ""); err != nil && err != syscall.EBUSY {
			return fmt.Errorf("failed bind mounting spec source %q to %q: %w", mount.Source, dst, err)
		}
	}
	return nil
}

func waitForResumeSignal() error {
	const resumeSignal = "=\n"
	var buf [1]byte
	matched := 0
	for {
		n, err := os.Stdin.Read(buf[:])
		if err != nil {
			return err
		}
		if n == 0 {
			continue
		}
		if buf[0] == resumeSignal[matched] {
			matched++
			if matched == len(resumeSignal) {
				return nil
			}
			continue
		}
		if buf[0] == resumeSignal[0] {
			matched = 1
		} else {
			matched = 0
		}
	}
}

func applyQEMUTerminalDefaults(info runtimeFlags) runtimeFlags {
	if len(info.entrypoint) == 0 && len(info.args) == 0 {
		info.entrypoint = []string{"/bin/sh"}
		info.args = []string{
			"-lc",
			"/sbin/openrc -q sysinit; /sbin/openrc -q boot; /sbin/openrc -q default; exec su - user || exec /bin/sh -i",
		}
	}
	info.env = appendEnvIfMissing(info.env, "TERM=xterm-256color")
	info.env = appendEnvIfMissing(info.env, "HOME=/root")
	return info
}

func appendEnvIfMissing(env []string, value string) []string {
	name, _, ok := strings.Cut(value, "=")
	if !ok {
		return appendIfMissing(env, value)
	}
	prefix := name + "="
	for _, existing := range env {
		if strings.HasPrefix(existing, prefix) {
			return env
		}
	}
	return append(env, value)
}

func mount(m inittype.MountInfo) error {
	log.Printf("mounting %+v\n", m)
	for _, d := range m.Dir {
		if err := os.MkdirAll(d.Path, os.FileMode(d.Mode)); err != nil {
			return fmt.Errorf("failed to create %q: %w", d.Path, err)
		}
	}
	for _, f := range m.File {
		cf, err := os.Create(f.Path)
		if err != nil {
			return fmt.Errorf("failed to create %q: %w", f.Path, err)
		}
		if _, err := cf.Write([]byte(f.Contents)); err != nil {
			return fmt.Errorf("failed to write contents to %q: %w", f.Path, err)
		}
		if err := cf.Close(); err != nil {
			return fmt.Errorf("failed to close %q: %w", f.Path, err)
		}
	}
	if err := syscall.Mount(m.Src, m.Dst, m.FSType, m.Flags, m.Data); err != nil {
		return fmt.Errorf("cannot mount %q %q %q: %w", m.Src, m.Dst, m.FSType, err)
	}
	if len(m.Cmd) > 0 {
		log.Println(m.Cmd)
		c := exec.Command(m.Cmd[0], m.Cmd[1:]...)
		c.Stdout = log.Writer()
		c.Stderr = log.Writer()
		// TODO: signal?
		if err := c.Run(); err != nil {
			return fmt.Errorf("failed to run command %+v: %w", m.Cmd, err)
		}
	}
	for _, d := range m.PostDir {
		if err := os.MkdirAll(d.Path, os.FileMode(d.Mode)); err != nil {
			return fmt.Errorf("failed to create %q: %w", d.Path, err)
		}
	}
	for _, f := range m.PostFile {
		cf, err := os.Create(f.Path)
		if err != nil {
			return fmt.Errorf("failed to create %q: %w", f.Path, err)
		}
		if _, err := cf.Write([]byte(f.Contents)); err != nil {
			return fmt.Errorf("failed to write contents to %q: %w", f.Path, err)
		}
		if err := cf.Close(); err != nil {
			return fmt.Errorf("failed to close %q: %w", f.Path, err)
		}
	}
	return nil
}

func mountAll(mounts []inittype.MountInfo) error {
	if len(mounts) == 0 {
		return nil
	}
	var wg sync.WaitGroup
	for _, m := range mounts {
		if m.Async {
			m := m
			wg.Add(1)
			go func() {
				defer wg.Done()
				if err := mount(m); err != nil {
					if m.Optional {
						log.Printf("failed optional mount %+v: %v", m, err)
					} else {
						panic(err)
					}
				}
			}()
		} else {
			if err := mount(m); err != nil {
				if m.Optional {
					log.Printf("failed optional mount %+v: %v", m, err)
				} else {
					return err
				}
			}
		}
	}

	wg.Wait()

	return nil
}

type runtimeFlags struct {
	mounts     []runtimespec.Mount
	env        []string
	entrypoint []string
	args       []string

	withNet bool
	mac     string
	bundle  string
	// again: return to the handshake after the command ("r: 1").
	again bool
	// direct: run the command in a chroot without runc ("d: 1").
	direct bool
}

func parseInfo(infoD []byte) (info runtimeFlags) {
	start := 0
	for i, b := range infoD {
		if b != '\n' || (i > 0 && infoD[i-1] == '\\') {
			continue
		}
		parseInfoLine(&info, string(bytes.ReplaceAll(infoD[start:i], []byte("\\\n"), []byte("\n"))))
		start = i + 1
	}
	if start < len(infoD) {
		parseInfoLine(&info, string(bytes.ReplaceAll(infoD[start:], []byte("\\\n"), []byte("\n"))))
	}
	return
}

func parseInfoLine(info *runtimeFlags, l string) {
	elms := strings.SplitN(l, ":", 2)
	if len(elms) != 2 {
		return
	}
	inst := elms[0]
	o := strings.TrimLeft(elms[1], " ")
	switch inst {
	case "m":
		if o == "" {
			return
		}
		info.mounts = append(info.mounts, runtimespec.Mount{
			Type:        "bind",
			Source:      filepath.Join("/mnt", rootFSTag, o),
			Destination: filepath.Join("/", o),
			Options:     []string{"bind"},
		})
	case "c":
		if len(info.args) == 0 {
			info.args = splitInfoArgs(o)
		}
	case "a":
		info.args = append(info.args, o)
	case "s":
		info.entrypoint = []string{"/bin/sh"}
		info.args = []string{"-c", o}
	case "x":
		script, err := hex.DecodeString(o)
		if err != nil {
			log.Printf("invalid shell script info record: %v", err)
			return
		}
		info.entrypoint = []string{"/bin/sh"}
		info.args = []string{"-c", string(script)}
	case "e":
		info.entrypoint = []string{o}
	case "env":
		info.env = append(info.env, o)
	case "n":
		info.withNet = true
		info.mac = o
	case "t":
		if o != "" {
			if err := exec.Command("date", "+%s", "-s", "@"+o).Run(); err != nil {
				log.Printf("failed setting date: %v", err)
			}
		}
	case "b":
		info.bundle = o
	case "r":
		info.again = o == "1"
	case "d":
		info.direct = o == "1"
	default:
		log.Printf("unsupported info prefix: %q", inst)
	}
}

func splitInfoLines(infoD []byte) []string {
	var lines []string
	start := 0
	for i, b := range infoD {
		if b != '\n' || (i > 0 && infoD[i-1] == '\\') {
			continue
		}
		lines = append(lines, strings.ReplaceAll(string(infoD[start:i]), "\\\n", "\n"))
		start = i + 1
	}
	if start < len(infoD) {
		lines = append(lines, strings.ReplaceAll(string(infoD[start:]), "\\\n", "\n"))
	}
	return lines
}

func splitInfoArgs(line string) []string {
	var args []string
	var b strings.Builder
	escaped := false
	for _, r := range line {
		if escaped {
			switch r {
			case ' ', '\n':
				b.WriteRune(r)
			default:
				b.WriteRune('\\')
				b.WriteRune(r)
			}
			escaped = false
			continue
		}
		switch r {
		case '\\':
			escaped = true
		case ' ':
			args = append(args, b.String())
			b.Reset()
		default:
			b.WriteRune(r)
		}
	}
	if escaped {
		b.WriteRune('\\')
	}
	args = append(args, b.String())
	return args
}

func unescapeInfoString(line string) string {
	var b strings.Builder
	escaped := false
	for _, r := range line {
		if escaped {
			switch r {
			case 'n':
				b.WriteByte('\n')
			case '\\':
				b.WriteByte('\\')
			default:
				b.WriteByte('\\')
				b.WriteRune(r)
			}
			escaped = false
			continue
		}
		if r == '\\' {
			escaped = true
			continue
		}
		b.WriteRune(r)
	}
	if escaped {
		b.WriteByte('\\')
	}
	return b.String()
}

func dropWasi0WorkspaceMount(info *runtimeFlags) {
	if info == nil || len(info.mounts) == 0 {
		return
	}
	filtered := make([]runtimespec.Mount, 0, len(info.mounts))
	for _, m := range info.mounts {
		if m.Destination == "/workspace" {
			log.Printf("dropping mount %q -> %q in favor of %q", m.Source, m.Destination, workspaceFSTag)
			continue
		}
		filtered = append(filtered, m)
	}
	info.mounts = filtered
}

func patchSpec(s runtimespec.Spec, info runtimeFlags, imageConfig imagespec.Image) runtimespec.Spec {
	s.Mounts = append(s.Mounts, info.mounts...)
	s.Process.Env = append(s.Process.Env, info.env...)
	s.Process.Capabilities = ensureCapability(s.Process.Capabilities, "CAP_SYS_ADMIN")
	s = ensureCgroup2Mount(s)
	s = ensureHVCDevices(s)
	s = disableDeviceCgroup(s)
	if info.withNet {
		s.Process.Capabilities = ensureCapability(s.Process.Capabilities, "CAP_NET_ADMIN")
	}
	entrypoint := info.entrypoint
	if len(entrypoint) == 0 {
		entrypoint = imageConfig.Config.Entrypoint
	}
	args := info.args
	if len(args) == 0 {
		args = imageConfig.Config.Cmd
	}
	processArgs := make([]string, len(entrypoint)+len(args))
	for i, value := range entrypoint {
		processArgs[i] = value
	}
	for i, value := range args {
		processArgs[len(entrypoint)+i] = value
	}
	s.Process.Args = processArgs
	return s
}

func ensureCgroup2Mount(s runtimespec.Spec) runtimespec.Spec {
	const dst = "/sys/fs/cgroup"
	for i, m := range s.Mounts {
		if m.Destination != dst {
			continue
		}
		s.Mounts[i] = runtimespec.Mount{
			Destination: dst,
			Type:        "cgroup2",
			Source:      "cgroup2",
			Options:     []string{"nosuid", "noexec", "nodev"},
		}
		return s
	}
	s.Mounts = append(s.Mounts, runtimespec.Mount{
		Destination: dst,
		Type:        "cgroup2",
		Source:      "cgroup2",
		Options:     []string{"nosuid", "noexec", "nodev"},
	})
	return s
}

func disableDeviceCgroup(s runtimespec.Spec) runtimespec.Spec {
	if s.Linux == nil || s.Linux.Resources == nil {
		return s
	}
	s.Linux.Resources.Devices = nil
	return s
}

func bringUpLoopback(strict bool) error {
	o, err := exec.Command("ip", "link", "set", "dev", "lo", "up").CombinedOutput()
	if err == nil {
		return nil
	}
	msg := strings.TrimSpace(string(o))
	if msg == "" {
		msg = "ip link set dev lo up"
	}
	err = fmt.Errorf("failed lo up: %s: %w", msg, err)
	if strict {
		return err
	}
	log.Printf("%v", err)
	return nil
}

func ensureCapability(caps *runtimespec.LinuxCapabilities, cap string) *runtimespec.LinuxCapabilities {
	if caps == nil {
		caps = &runtimespec.LinuxCapabilities{}
	}
	caps.Bounding = appendIfMissing(caps.Bounding, cap)
	caps.Effective = appendIfMissing(caps.Effective, cap)
	caps.Inheritable = appendIfMissing(caps.Inheritable, cap)
	caps.Permitted = appendIfMissing(caps.Permitted, cap)
	caps.Ambient = appendIfMissing(caps.Ambient, cap)
	return caps
}

func appendIfMissing(vals []string, item string) []string {
	for _, v := range vals {
		if v == item {
			return vals
		}
	}
	return append(vals, item)
}

func ensureHVCDeviceAccess(s runtimespec.Spec) runtimespec.Spec {
	if s.Linux == nil {
		s.Linux = &runtimespec.Linux{}
	}
	if s.Linux.Resources == nil {
		s.Linux.Resources = &runtimespec.LinuxResources{}
	}
	major := int64(229)
	minorAll := int64(-1)
	rule := runtimespec.LinuxDeviceCgroup{
		Allow:  true,
		Type:   "c",
		Major:  &major,
		Minor:  &minorAll,
		Access: "rwm",
	}
	for _, existing := range s.Linux.Resources.Devices {
		if existing.Allow &&
			existing.Type == rule.Type &&
			existing.Major != nil &&
			*existing.Major == major &&
			existing.Minor != nil &&
			*existing.Minor == minorAll &&
			existing.Access == rule.Access {
			return s
		}
	}
	s.Linux.Resources.Devices = append(s.Linux.Resources.Devices, rule)
	return s
}

// hvcDeviceCount matches tinyarm's virtio consoles (config.max_console_devices).
const hvcDeviceCount = 16

func ensureHVCDevices(s runtimespec.Spec) runtimespec.Spec {
	if s.Linux == nil {
		s.Linux = &runtimespec.Linux{}
	}
	perm := os.FileMode(0620)
	uid := uint32(0)
	gid := uint32(0)
	major := int64(229)

	for i := 0; i < hvcDeviceCount; i++ {
		path := fmt.Sprintf("/dev/hvc%d", i)
		minor := int64(i)
		if hasLinuxDevicePath(s.Linux.Devices, path) {
			continue
		}
		s.Linux.Devices = append(s.Linux.Devices, runtimespec.LinuxDevice{
			Path:     path,
			Type:     "c",
			Major:    major,
			Minor:    minor,
			FileMode: &perm,
			UID:      &uid,
			GID:      &gid,
		})
	}
	return s
}

func hasLinuxDevicePath(devices []runtimespec.LinuxDevice, path string) bool {
	for _, d := range devices {
		if d.Path == path {
			return true
		}
	}
	return false
}

const (
	RNDADDENTROPY = 0x40085203 // ioctl code from <linux/random.h>
)

type RandPoolInfo struct {
	EntropyCount int32     // Bits of entropy
	BufSize      int32     // Size of buffer
	Buf          [512]byte // Replace with slice if dynamic
}

// injectUnsafeRandomEntropy is a hack to inject entropy to /dev/random.
// Needs to be removed once we have a real rng source via VirtIO.
func injectUnsafeRandomEntropy() error {
	const numBytes = 32 // 256 bits is enough
	var entropyBuf [512]byte

	// Fill entropyBuf with pseudo-random data
	n, err := mathrand.Read(entropyBuf[:numBytes])
	if err != nil || n != numBytes {
		return fmt.Errorf("failed to read crypto/rand: %w", err)
	}

	// Lie about 8 bits of entropy per byte.
	entropyBits := int32(numBytes * 8)

	info := RandPoolInfo{
		EntropyCount: entropyBits,
		BufSize:      int32(numBytes),
	}
	copy(info.Buf[:], entropyBuf[:numBytes])

	f, err := os.OpenFile("/dev/random", os.O_RDWR, 0)
	if err != nil {
		return fmt.Errorf("failed to open /dev/random: %w", err)
	}
	defer f.Close()

	_, _, errno := syscall.Syscall(
		syscall.SYS_IOCTL,
		f.Fd(),
		uintptr(RNDADDENTROPY),
		uintptr(unsafe.Pointer(&info)),
	)
	if errno != 0 {
		return fmt.Errorf("ioctl RNDADDENTROPY failed: %v", errno)
	}

	log.Println("/dev/random entropy injected successfully")
	return nil
}
