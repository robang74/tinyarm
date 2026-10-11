package main

import (
	"fmt"
	"testing"

	runtimespec "github.com/opencontainers/runtime-spec/specs-go"
)

func TestTinyARM9PMountDataDefaultAndOverrides(t *testing.T) {
	t.Setenv("TINYARM_9P_MSIZE", "")
	t.Setenv("TINYARM_9P_EXTRA_OPTS", "")
	if got, want := tinyARM9PMountData(), "trans=virtio,version=9p2000.L,msize=512000"; got != want {
		t.Fatalf("mount data = %q, want %q", got, want)
	}

	t.Setenv("TINYARM_9P_MSIZE", "512000")
	t.Setenv("TINYARM_9P_EXTRA_OPTS", ",cache=loose,directio,")
	if got, want := tinyARM9PMountData(), "trans=virtio,version=9p2000.L,msize=512000,cache=loose,directio"; got != want {
		t.Fatalf("mount data = %q, want %q", got, want)
	}
}

func TestTinyARM9PMountDataRejectsInvalidOverrides(t *testing.T) {
	t.Setenv("TINYARM_9P_MSIZE", "4096")
	t.Setenv("TINYARM_9P_EXTRA_OPTS", "cache=loose directio")
	if got, want := tinyARM9PMountData(), "trans=virtio,version=9p2000.L,msize=512000"; got != want {
		t.Fatalf("mount data = %q, want %q", got, want)
	}
}

func TestEnsureCgroup2Mount(t *testing.T) {
	spec := runtimespec.Spec{
		Mounts: []runtimespec.Mount{
			{Destination: "/proc", Type: "proc", Source: "proc"},
			{Destination: "/sys", Type: "sysfs", Source: "sysfs", Options: []string{"ro"}},
		},
	}

	got := ensureCgroup2Mount(spec)
	if len(got.Mounts) != 3 {
		t.Fatalf("mounts = %#v", got.Mounts)
	}
	mount := got.Mounts[2]
	if mount.Destination != "/sys/fs/cgroup" || mount.Type != "cgroup2" || mount.Source != "cgroup2" {
		t.Fatalf("cgroup mount = %#v", mount)
	}
}

func TestDisableDeviceCgroup(t *testing.T) {
	major := int64(1)
	minor := int64(3)
	spec := runtimespec.Spec{
		Linux: &runtimespec.Linux{
			Resources: &runtimespec.LinuxResources{
				Devices: []runtimespec.LinuxDeviceCgroup{
					{Allow: false, Access: "rwm"},
					{Allow: true, Type: "c", Major: &major, Minor: &minor, Access: "rwm"},
				},
			},
		},
	}

	got := disableDeviceCgroup(spec)
	if got.Linux == nil || got.Linux.Resources == nil {
		t.Fatalf("linux resources unexpectedly removed: %#v", got)
	}
	if got.Linux.Resources.Devices != nil {
		t.Fatalf("device cgroup rules = %#v, want nil", got.Linux.Resources.Devices)
	}
}

func TestParseInfoCommandArgs(t *testing.T) {
	info := parseInfo([]byte("e: /bin/sh\nc: -c echo\\ TINYARM_AARCH64_BOOT_OK;\\ uname\\ -m;\\ cat\\ /etc/alpine-release\nt: 1777386805\n"))

	if len(info.entrypoint) != 1 || info.entrypoint[0] != "/bin/sh" {
		t.Fatalf("entrypoint = %#v", info.entrypoint)
	}
	want := []string{"-c", "echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/alpine-release"}
	if len(info.args) != len(want) {
		t.Fatalf("args = %#v", info.args)
	}
	for i := range want {
		if info.args[i] != want[i] {
			t.Fatalf("args[%d] = %q, want %q", i, info.args[i], want[i])
		}
	}
}

func TestParseInfoPerArgLinesOverrideLegacyCommandLine(t *testing.T) {
	info := parseInfo([]byte("e: /bin/sh\na: -c\na: echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/alpine-release\nc: ignored legacy fallback\nt: 1777386805\n"))

	want := []string{"-c", "echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/alpine-release"}
	if len(info.args) != len(want) {
		t.Fatalf("args = %#v", info.args)
	}
	for i := range want {
		if info.args[i] != want[i] {
			t.Fatalf("args[%d] = %q, want %q", i, info.args[i], want[i])
		}
	}
}

func TestParseInfoShellScriptLineOverridesIncrementalArgs(t *testing.T) {
	info := parseInfo([]byte("e: /bin/sh\na: -c\ns: echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/alpine-release\nt: 1777386805\n"))

	want := []string{"-c", "echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/alpine-release"}
	if len(info.entrypoint) != 1 || info.entrypoint[0] != "/bin/sh" {
		t.Fatalf("entrypoint = %#v", info.entrypoint)
	}
	if len(info.args) != len(want) {
		t.Fatalf("args = %#v", info.args)
	}
	for i := range want {
		if info.args[i] != want[i] {
			t.Fatalf("args[%d] = %q, want %q", i, info.args[i], want[i])
		}
	}
}

func TestParseInfoHexShellScriptOverridesIncrementalArgs(t *testing.T) {
	info := parseInfo([]byte("e: /bin/sh\na: -c\nx: 736574202d65750a7072696e7466202225735c6e22206f6b0a\nt: 1777386805\n"))

	want := []string{"-c", "set -eu\nprintf \"%s\\n\" ok\n"}
	if len(info.entrypoint) != 1 || info.entrypoint[0] != "/bin/sh" {
		t.Fatalf("entrypoint = %#v", info.entrypoint)
	}
	if len(info.args) != len(want) {
		t.Fatalf("args = %#v", info.args)
	}
	for i := range want {
		if info.args[i] != want[i] {
			t.Fatalf("args[%d] = %q, want %q", i, info.args[i], want[i])
		}
	}
}

func TestEnsureHVCDevicesCreatesAllConsoles(t *testing.T) {
	s := ensureHVCDevices(runtimespec.Spec{})
	if got := len(s.Linux.Devices); got != 16 {
		t.Fatalf("devices = %d, want 16", got)
	}
	for i, d := range s.Linux.Devices {
		if want := fmt.Sprintf("/dev/hvc%d", i); d.Path != want || d.Major != 229 || d.Minor != int64(i) {
			t.Fatalf("device %d = %s %d:%d, want %s 229:%d", i, d.Path, d.Major, d.Minor, want, i)
		}
	}
	// Idempotent.
	if got := len(ensureHVCDevices(s).Linux.Devices); got != 16 {
		t.Fatalf("second call: devices = %d, want 16", got)
	}
}
