package main

import (
	"slices"
	"testing"
)

func TestBootConfigWithRunc(t *testing.T) {
	cfg, err := generateBootConfig(false, false, "/oci/image.json", "/oci/spec.json", "/oci/rootfs", false, "", false, false)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Direct {
		t.Error("a runc build runs the command directly")
	}
	if len(cfg.Cmd) != 1 || cfg.Cmd[0][0] != "/sbin/runc" {
		t.Fatalf("cmd = %q, want runc", cfg.Cmd)
	}
	if want := []string{"vmtouch", "-tv", "/sbin/runc", "/sbin/init"}; len(cfg.CmdPreRun) != 1 || !slices.Equal(cfg.CmdPreRun[0], want) {
		t.Errorf("pre-run = %q, want %q", cfg.CmdPreRun, want)
	}
}

func TestBootConfigWithoutRunc(t *testing.T) {
	for _, external := range []bool{false, true} {
		cfg, err := generateBootConfig(false, false, "/oci/image.json", "/oci/spec.json", "/oci/rootfs", true, "", external, true)
		if err != nil {
			t.Fatal(err)
		}
		if !cfg.Direct {
			t.Errorf("external=%t: a build without runc must run the command directly", external)
		}
		if len(cfg.Cmd) != 0 {
			t.Errorf("external=%t: cmd = %q, want none", external, cfg.Cmd)
		}
		if len(cfg.CmdPreRun) != 0 {
			t.Errorf("external=%t: pre-run = %q with no vmtouch", external, cfg.CmdPreRun)
		}
	}
	cfg, err := generateBootConfig(false, false, "/oci/image.json", "/oci/spec.json", "/oci/rootfs", false, "", false, true)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"vmtouch", "-tv", "/sbin/init"}; len(cfg.CmdPreRun) != 1 || !slices.Equal(cfg.CmdPreRun[0], want) {
		t.Errorf("pre-run = %q, want %q (no runc to preload)", cfg.CmdPreRun, want)
	}
}
