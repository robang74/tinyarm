package main

import "testing"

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
