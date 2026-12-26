package main

import (
	"testing"

	"github.com/mizaawa/mewhub/server/internal/config"
)

func TestMewhubdSelfTest(t *testing.T) {
	paths := config.ResolvePathsWithEnv(t.TempDir(), "linux", 1000)
	if err := runSelfTest(paths); err != nil {
		t.Fatalf("runSelfTest failed: %v", err)
	}
}
