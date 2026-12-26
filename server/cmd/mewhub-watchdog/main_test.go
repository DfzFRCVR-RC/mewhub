package main

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestWatchdogTentativeTwoCrashAutoRollbackAndBlacklist(t *testing.T) {
	home := t.TempDir()
	relV1 := filepath.Join(home, "releases", "2.0.0")
	relV2 := filepath.Join(home, "releases", "2.0.1")
	_ = os.MkdirAll(filepath.Join(relV1, "bin"), 0o755)
	_ = os.MkdirAll(filepath.Join(relV2, "bin"), 0o755)
	_ = os.MkdirAll(filepath.Join(home, "state"), 0o700)

	readySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer readySrv.Close()

	v1Script := "#!/bin/sh\nexec sleep 30\n"
	v2Script := "#!/bin/sh\nexit 1\n"
	_ = os.WriteFile(filepath.Join(relV1, "bin", "mewhubd"), []byte(v1Script), 0o755)
	_ = os.WriteFile(filepath.Join(relV2, "bin", "mewhubd"), []byte(v2Script), 0o755)

	_ = os.Symlink(relV1, filepath.Join(home, "previous"))
	_ = os.Symlink(relV2, filepath.Join(home, "current"))

	sup := newSupervisor(home, readySrv.URL+"/readyz", 2*time.Second, 150*time.Millisecond)
	sup.restartDelay = 50 * time.Millisecond

	if err := sup.saveUpdaterState(updaterState{
		CurrentVersion:  "2.0.1",
		PreviousVersion: "2.0.0",
		State:           "tentative",
		Tentative:       true,
	}); err != nil {
		t.Fatalf("saveUpdaterState: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		sup.run(ctx)
		close(done)
	}()

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		st := sup.statusSnapshot()
		if st.Ready && st.UpdaterState.CurrentVersion == "2.0.0" && st.UpdaterState.State == "rolled_back" {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}

	st := sup.statusSnapshot()
	if !st.Ready || st.UpdaterState.CurrentVersion != "2.0.0" {
		cancel()
		<-done
		t.Fatalf("expected auto-rollback to 2.0.0 and ready=true, got %+v", st)
	}

	curTarget, err := os.Readlink(filepath.Join(home, "current"))
	if err != nil || filepath.Base(curTarget) != "2.0.0" {
		cancel()
		<-done
		t.Fatalf("expected current symlink -> 2.0.0, got %q err=%v", curTarget, err)
	}

	rawBad, err := os.ReadFile(filepath.Join(home, "state", badVersionsFileName))
	if err != nil {
		cancel()
		<-done
		t.Fatalf("read bad-versions.json: %v", err)
	}
	var bad []badVersionEntry
	if err := json.Unmarshal(rawBad, &bad); err != nil || len(bad) != 1 || bad[0].Version != "2.0.1" {
		cancel()
		<-done
		t.Fatalf("expected 2.0.1 in bad-versions.json, got %s", string(rawBad))
	}

	// Verify minimal safe-mode status socket serves /status cleanly.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	go sup.serveSafeMode(ctx, ln)
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatalf("dial safe mode: %v", err)
	}
	_, _ = conn.Write([]byte("GET /status HTTP/1.1\r\nHost: localhost\r\n\r\n"))
	line, _ := bufio.NewReader(conn).ReadString('\n')
	_ = conn.Close()
	if !strings.Contains(line, "200 OK") {
		t.Fatalf("expected 200 OK from safe-mode /status, got %q", line)
	}

	cancel()
	<-done
}
