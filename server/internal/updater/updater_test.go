package updater

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func buildTestTarGz(t *testing.T, files map[string]string) ([]byte, string) {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for name, content := range files {
		hdr := &tar.Header{
			Name: name,
			Mode: 0o755,
			Size: int64(len(content)),
		}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatalf("write tar header: %v", err)
		}
		if _, err := tw.Write([]byte(content)); err != nil {
			t.Fatalf("write tar body: %v", err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatalf("close tar: %v", err)
	}
	if err := gz.Close(); err != nil {
		t.Fatalf("close gz: %v", err)
	}
	raw := buf.Bytes()
	sum := sha256.Sum256(raw)
	return raw, hex.EncodeToString(sum[:])
}

func TestUpdaterCheckApplyTentativeRollbackAndBlacklist(t *testing.T) {
	homeDir := t.TempDir()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen ed25519: %v", err)
	}
	pubB64 := base64.RawURLEncoding.EncodeToString(pub)

	// Seed initial v2.0.0.0 release slot and current symlink.
	relV1 := filepath.Join(homeDir, "releases", "2.0.0.0")
	if err := os.MkdirAll(filepath.Join(relV1, "bin"), 0o755); err != nil {
		t.Fatalf("mkdir v1: %v", err)
	}
	if err := os.WriteFile(filepath.Join(relV1, "bin", "mewhubd"), []byte("v1"), 0o755); err != nil {
		t.Fatalf("write v1: %v", err)
	}
	if err := os.Symlink(relV1, filepath.Join(homeDir, "current")); err != nil {
		t.Fatalf("symlink v1: %v", err)
	}

	tarBytes, tarSHA := buildTestTarGz(t, map[string]string{
		"pack.json":   `{"pack_version":"2.0.0.1","pack_serial":2,"codex_version":"0.180.0"}`,
		"bin/mewhubd": "v2-binary",
	})

	plat := currentPlatformKey()
	var manifestBytes []byte
	var sigB64 string
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "workpack-manifest.json"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(manifestBytes)
		case strings.HasSuffix(r.URL.Path, "workpack-manifest.json.sig"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(sigB64))
		case strings.HasSuffix(r.URL.Path, ".tar.gz"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(tarBytes)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	manifest := PackManifest{
		ManifestVersion: 1,
		PackVersion:     "2.0.0.1",
		PackSerial:      2,
		Channel:         "stable",
		ReleasedAt:      time.Now().UTC().Format(time.RFC3339),
		ExpiresAt:       time.Now().UTC().Add(14 * 24 * time.Hour).Format(time.RFC3339),
		KeyID:           "k1",
		CodexVersion:    "0.180.0",
		Compat:          PackCompat{MinAppVersion: "2.0.0", ProtocolVersion: 1, SchemaVersion: 3},
		Artifacts: map[string]PackArtifact{
			plat: {
				URL:    srv.URL + "/MewHub-WorkPack-2.0.0.1-" + plat + ".tar.gz",
				SHA256: tarSHA,
				Size:   int64(len(tarBytes)),
			},
		},
	}
	manifestBytes, _ = json.Marshal(manifest)
	sigB64 = base64.RawURLEncoding.EncodeToString(ed25519.Sign(priv, manifestBytes))

	drained := false
	var stages []string
	mgr := NewManager(homeDir, "2.0.0.0", "0.180.0", "stable", pubB64, func(ev ProgressEvent) {
		stages = append(stages, ev.Stage)
	}, func(_ context.Context) error {
		drained = true
		return nil
	})

	// 1. CheckUpdate verifies Ed25519 signature and detects available version.
	gotManifest, err := mgr.CheckUpdate(context.Background(), srv.URL)
	if err != nil {
		t.Fatalf("CheckUpdate: %v", err)
	}
	if gotManifest.PackVersion != "2.0.0.1" {
		t.Fatalf("unexpected manifest version: %s", gotManifest.PackVersion)
	}
	if st := mgr.Status(); st.AvailableVersion != "2.0.0.1" {
		t.Fatalf("expected AvailableVersion=2.0.0.1, got %+v", st)
	}

	// 2. ApplyFromManifest downloads, verifies, extracts, drains, and switches into TENTATIVE.
	if err := mgr.ApplyFromManifest(context.Background(), *gotManifest, sigB64, srv.URL); err != nil {
		t.Fatalf("ApplyFromManifest: %v", err)
	}
	if !drained {
		t.Fatal("expected onDrain callback to be invoked")
	}
	st := mgr.Status()
	if st.CurrentVersion != "2.0.0.1" || st.PreviousVersion != "2.0.0.0" || !st.Tentative || st.State != "tentative" {
		t.Fatalf("unexpected status after apply: %+v", st)
	}
	curBin, err := os.ReadFile(filepath.Join(homeDir, "current", "bin", "mewhubd"))
	if err != nil || string(curBin) != "v2-binary" {
		t.Fatalf("expected v2-binary in current slot, got %q err=%v", curBin, err)
	}

	// 3. First crash during TENTATIVE does NOT roll back yet.
	rolled, err := mgr.RecordCrashAndMaybeRollback()
	if err != nil || rolled {
		t.Fatalf("1st crash should not rollback yet: rolled=%v err=%v", rolled, err)
	}

	// 4. Second crash during TENTATIVE rolls back automatically and writes bad-versions.json!
	rolled, err = mgr.RecordCrashAndMaybeRollback()
	if err != nil || !rolled {
		t.Fatalf("2nd crash must trigger rollback: rolled=%v err=%v", rolled, err)
	}
	stAfter := mgr.Status()
	if stAfter.CurrentVersion != "2.0.0.0" || stAfter.Tentative || stAfter.State != "rolled_back" {
		t.Fatalf("unexpected status after rollback: %+v", stAfter)
	}
	curBinAfter, _ := os.ReadFile(filepath.Join(homeDir, "current", "bin", "mewhubd"))
	if string(curBinAfter) != "v1" {
		t.Fatalf("expected current symlink restored to v1, got %q", curBinAfter)
	}

	// 5. Re-checking the now-blacklisted version must be rejected!
	if _, err := mgr.CheckUpdate(context.Background(), srv.URL); err == nil || !strings.Contains(err.Error(), "blacklisted") {
		t.Fatalf("expected blacklisted error, got %v", err)
	}
}

func TestUpdaterChunkUploadAndMarkConfirmed(t *testing.T) {
	homeDir := t.TempDir()
	tarBytes, tarSHA := buildTestTarGz(t, map[string]string{
		"pack.json":   `{"pack_version":"2.0.0.2","pack_serial":3,"codex_version":"0.180.0"}`,
		"bin/mewhubd": "chunked-v3",
	})

	mgr := NewManager(homeDir, "2.0.0.0", "0.180.0", "stable", "", nil, nil)

	// Upload in 2 chunks simulating mobile offline relay.
	mid := len(tarBytes) / 2
	req1 := httptest.NewRequest(http.MethodPost, "/api/v1/pack/upload", bytes.NewReader(tarBytes[:mid]))
	req1.Header.Set("X-Upload-Id", "mobile-relay-1")
	req1.Header.Set("X-Chunk-Offset", "0")
	req1.Header.Set("X-Total-Size", strconv.Itoa(len(tarBytes)))
	req1.Header.Set("X-Expected-SHA256", tarSHA)
	rec1 := httptest.NewRecorder()
	mgr.HandleChunkUpload(rec1, req1)
	if rec1.Code != http.StatusOK || !strings.Contains(rec1.Body.String(), `"chunk_received"`) {
		t.Fatalf("chunk 1 failed: %d %s", rec1.Code, rec1.Body.String())
	}

	req2 := httptest.NewRequest(http.MethodPost, "/api/v1/pack/upload", bytes.NewReader(tarBytes[mid:]))
	req2.Header.Set("X-Upload-Id", "mobile-relay-1")
	req2.Header.Set("X-Chunk-Offset", strconv.Itoa(mid))
	req2.Header.Set("X-Total-Size", strconv.Itoa(len(tarBytes)))
	req2.Header.Set("X-Expected-SHA256", tarSHA)
	rec2 := httptest.NewRecorder()
	mgr.HandleChunkUpload(rec2, req2)
	if rec2.Code != http.StatusOK || !strings.Contains(rec2.Body.String(), `"applied":true`) {
		t.Fatalf("chunk 2 failed: %d %s", rec2.Code, rec2.Body.String())
	}

	if st := mgr.Status(); st.CurrentVersion != "2.0.0.2" || !st.Tentative {
		t.Fatalf("unexpected status after chunk upload: %+v", st)
	}

	// MarkConfirmed promotes to confirmed; crashes afterward do not roll back.
	if err := mgr.MarkConfirmed(); err != nil {
		t.Fatalf("MarkConfirmed: %v", err)
	}
	if st := mgr.Status(); st.Tentative || st.State != "confirmed" {
		t.Fatalf("expected confirmed state, got %+v", st)
	}
	if rolled, err := mgr.RecordCrashAndMaybeRollback(); err != nil || rolled {
		t.Fatalf("confirmed release should not auto-rollback: rolled=%v err=%v", rolled, err)
	}
}

func TestUpdaterRejectsZipSlipAndExpiredManifest(t *testing.T) {
	homeDir := t.TempDir()
	mgr := NewManager(homeDir, "2.0.0.0", "0.180.0", "stable", "", nil, nil)

	// Zip-slip tarball must be rejected.
	badTar, badSHA := buildTestTarGz(t, map[string]string{
		"../../escape.txt": "pwned",
	})
	badPath := filepath.Join(homeDir, "bad.tar.gz")
	_ = os.WriteFile(badPath, badTar, 0o600)
	if err := mgr.ApplyFromTarball(context.Background(), badPath, badSHA, nil, ""); err == nil || !strings.Contains(err.Error(), "unsafe tar entry") {
		t.Fatalf("expected zip-slip rejection, got %v", err)
	}

	// Expired manifest must be rejected (anti-freeze protection).
	expired := PackManifest{
		PackVersion: "2.0.0.9",
		PackSerial:  9,
		ExpiresAt:   time.Now().UTC().Add(-1 * time.Hour).Format(time.RFC3339),
	}
	if err := mgr.validateManifestPolicy(&expired); err == nil || !strings.Contains(err.Error(), "expired") {
		t.Fatalf("expected expired manifest rejection, got %v", err)
	}
}

func TestUpdaterLoadsCurrentPackJSONWhenNoStateFile(t *testing.T) {
	homeDir := t.TempDir()
	relDir := filepath.Join(homeDir, "releases", "2.0.0.0")
	if err := os.MkdirAll(relDir, 0o755); err != nil {
		t.Fatalf("mkdir relDir: %v", err)
	}
	if err := os.WriteFile(
		filepath.Join(relDir, "pack.json"),
		[]byte(`{"pack_version":"2.0.0.0","pack_serial":2000000,"codex_version":"0.180.0"}`),
		0o644,
	); err != nil {
		t.Fatalf("write pack.json: %v", err)
	}
	if err := os.Symlink(relDir, filepath.Join(homeDir, "current")); err != nil {
		t.Fatalf("symlink current: %v", err)
	}

	// Simulate fresh install without state/updater-state.json where binary passed "2.0.0".
	mgr := NewManager(homeDir, "2.0.0", "0.180.0", "stable", "", nil, nil)
	st := mgr.Status()
	if st.CurrentVersion != "2.0.0.0" || st.PackSerial != 2000000 || st.CodexVersion != "0.180.0" {
		t.Fatalf("expected status initialized from current/pack.json, got %+v", st)
	}

	// CheckUpdate returning the same 2.0.0.0 version must NOT falsely advertise an update.
	manifest := PackManifest{
		ManifestVersion: 1,
		PackVersion:     "2.0.0.0",
		PackSerial:      2000000,
		Channel:         "stable",
		ReleasedAt:      time.Now().UTC().Format(time.RFC3339),
		ExpiresAt:       time.Now().UTC().Add(365 * 24 * time.Hour).Format(time.RFC3339),
	}
	manifestBytes, _ := json.Marshal(manifest)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(manifestBytes)
	}))
	defer srv.Close()

	if _, err := mgr.CheckUpdate(context.Background(), srv.URL); err != nil {
		t.Fatalf("CheckUpdate: %v", err)
	}
	if st2 := mgr.Status(); st2.AvailableVersion != "" {
		t.Fatalf("expected no false update available on 2.0.0.0, got %+v", st2)
	}
}

func TestUpdaterApplyFromManifestUsesCachedSigWhenPinned(t *testing.T) {
	homeDir := t.TempDir()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen ed25519: %v", err)
	}
	pubB64 := base64.RawURLEncoding.EncodeToString(pub)

	tarBytes, tarSHA := buildTestTarGz(t, map[string]string{
		"pack.json":   `{"pack_version":"2.0.0.1","pack_serial":2000001,"codex_version":"0.180.0"}`,
		"bin/mewhubd": "pinned-cached-sig-binary",
	})
	plat := currentPlatformKey()

	var manifestBytes []byte
	var sigB64 string
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "workpack-manifest.json"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(manifestBytes)
		case strings.HasSuffix(r.URL.Path, "workpack-manifest.json.sig"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(sigB64))
		case strings.HasSuffix(r.URL.Path, ".tar.gz"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(tarBytes)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	manifest := PackManifest{
		ManifestVersion: 1,
		PackVersion:     "2.0.0.1",
		PackSerial:      2000001,
		Channel:         "stable",
		ReleasedAt:      time.Now().UTC().Format(time.RFC3339),
		ExpiresAt:       time.Now().UTC().Add(365 * 24 * time.Hour).Format(time.RFC3339),
		KeyID:           "k1",
		CodexVersion:    "0.180.0",
		Compat:          PackCompat{MinAppVersion: "2.0.0", ProtocolVersion: 1, SchemaVersion: 3},
		Artifacts: map[string]PackArtifact{
			plat: {
				URL:    srv.URL + "/MewHub-WorkPack-2.0.0.1-" + plat + ".tar.gz",
				SHA256: tarSHA,
				Size:   int64(len(tarBytes)),
			},
		},
	}
	manifestBytes, _ = json.Marshal(manifest)
	sigB64 = base64.RawURLEncoding.EncodeToString(ed25519.Sign(priv, manifestBytes))

	mgr := NewManager(homeDir, "2.0.0.0", "0.180.0", "stable", pubB64, nil, nil)
	gotManifest, err := mgr.CheckUpdate(context.Background(), srv.URL)
	if err != nil {
		t.Fatalf("CheckUpdate: %v", err)
	}

	// Pass empty sigB64 (same as /api/v1/admin/upgrade & mewhubctl upgrade); cached verified sig must be used.
	if err := mgr.ApplyFromManifest(context.Background(), *gotManifest, "", srv.URL); err != nil {
		t.Fatalf("ApplyFromManifest with cached sig failed: %v", err)
	}
	if st := mgr.Status(); st.CurrentVersion != "2.0.0.1" {
		t.Fatalf("expected CurrentVersion=2.0.0.1, got %+v", st)
	}

	// An uncached manifest with empty sigB64 MUST still be rejected when pinnedPubKey is set.
	uncached := manifest
	uncached.PackVersion = "2.0.0.99"
	uncached.PackSerial = 2000099
	if err := mgr.ApplyFromManifest(context.Background(), uncached, "", srv.URL); err == nil || !strings.Contains(err.Error(), "requires manifest signature") {
		t.Fatalf("expected uncached manifest without signature to fail, got %v", err)
	}
}
