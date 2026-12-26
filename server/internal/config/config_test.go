package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestResolvePathsWithEnv(t *testing.T) {
	p := ResolvePathsWithEnv("/custom/mewhub", "linux", 1000)
	if p.HomeDir != "/custom/mewhub" {
		t.Fatalf("expected /custom/mewhub, got %s", p.HomeDir)
	}
	if p.DataDir != "/custom/mewhub/data" {
		t.Fatalf("expected /custom/mewhub/data, got %s", p.DataDir)
	}

	rootPaths := ResolvePathsWithEnv("", "linux", 0)
	if rootPaths.HomeDir != "/opt/mewhub" || rootPaths.DataDir != "/var/lib/mewhub" {
		t.Fatalf("unexpected root linux paths: %+v", rootPaths)
	}

	macPaths := ResolvePathsWithEnv("", "darwin", 501)
	if !strings.HasSuffix(macPaths.HomeDir, filepath.Join(".local", "share", "mewhub")) {
		t.Fatalf("unexpected darwin path: %s", macPaths.HomeDir)
	}
}

func TestParseProcMeminfoAndLowMemory(t *testing.T) {
	lowSample := "MemTotal:        1048576 kB\nMemFree:          512000 kB\n"
	total, err := ParseProcMeminfo(strings.NewReader(lowSample))
	if err != nil {
		t.Fatalf("ParseProcMeminfo error: %v", err)
	}
	if total != 1024*1024*1024 {
		t.Fatalf("expected 1 GiB, got %d", total)
	}
	if !IsLowMemoryBytes(total) {
		t.Fatalf("expected 1 GiB to trigger low memory profile")
	}

	highSample := "MemTotal:        4194304 kB\n"
	totalHigh, err := ParseProcMeminfo(strings.NewReader(highSample))
	if err != nil {
		t.Fatalf("ParseProcMeminfo error: %v", err)
	}
	if IsLowMemoryBytes(totalHigh) {
		t.Fatalf("expected 4 GiB not to trigger low memory profile")
	}
}

func TestConfigSaveLoadAndKeys(t *testing.T) {
	tmp := t.TempDir()
	paths := ResolvePathsWithEnv(tmp, "linux", 1000)
	if err := paths.EnsureDirs(); err != nil {
		t.Fatalf("EnsureDirs: %v", err)
	}

	cfg := DefaultConfig()
	cfg.NodeName = "test-vps"
	cfg.PublicIP = "203.0.113.42"
	ApplyLowMemoryProfile(cfg)

	if err := EnsureNodeKeys(cfg); err != nil {
		t.Fatalf("EnsureNodeKeys: %v", err)
	}
	if !strings.HasPrefix(cfg.NodeID, "ed25519:") {
		t.Fatalf("unexpected NodeID: %s", cfg.NodeID)
	}

	if err := Save(paths.ConfigFile, cfg); err != nil {
		t.Fatalf("Save: %v", err)
	}
	fi, err := os.Stat(paths.ConfigFile)
	if err != nil {
		t.Fatalf("Stat: %v", err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", fi.Mode().Perm())
	}

	loaded, err := Load(paths.ConfigFile)
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if loaded.NodeID != cfg.NodeID || !loaded.LowMemoryMode || loaded.MaxConcurrentTurns != 1 {
		t.Fatalf("loaded mismatch: %+v", loaded)
	}
	if _, err := loaded.Ed25519PrivateKey(); err != nil {
		t.Fatalf("Ed25519PrivateKey: %v", err)
	}
	if _, err := loaded.X25519PrivateKey(); err != nil {
		t.Fatalf("X25519PrivateKey: %v", err)
	}
}
