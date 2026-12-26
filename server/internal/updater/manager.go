package updater

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	defaultManifestURL   = "https://github.com/mizaawa/mewhub/releases/latest/download/workpack-manifest.json"
	defaultProtocolVer   = 1
	tentativeCrashLimit  = 2
	maxChunkSizeBytes    = 64 << 20
	maxTarballSizeBytes  = 1024 << 20
	updaterStateFileName = "updater-state.json"
	badVersionsFileName  = "bad-versions.json"
)

// Manager coordinates checking, verifying, downloading, staging, applying,
// confirming, and rolling back MewHub WorkPack releases.
type Manager struct {
	mu              sync.Mutex
	homeDir         string
	pinnedPubKey    ed25519.PublicKey
	pinnedPubKeyB64 string
	onProgress      func(ProgressEvent)
	onDrain         func(ctx context.Context) error
	httpClient      *http.Client

	state        persistedUpdaterState
	lastRawBytes map[string][]byte // keyed by pack_version:pack_serial for signature verification
	lastSigs     map[string]string // keyed by pack_version:pack_serial for verified manifest signatures
	uploadMu     sync.Mutex
}

// NewManager creates an updater Manager rooted at homeDir ($MEWHUB_HOME).
func NewManager(
	homeDir, currentVer, codexVer, channel string,
	pinnedPubKeyB64 string,
	onProgress func(ProgressEvent),
	onDrain func(ctx context.Context) error,
) *Manager {
	if channel == "" {
		channel = "stable"
	}
	m := &Manager{
		homeDir:         homeDir,
		pinnedPubKeyB64: strings.TrimSpace(pinnedPubKeyB64),
		onProgress:      onProgress,
		onDrain:         onDrain,
		httpClient:      &http.Client{Timeout: 10 * time.Minute},
		lastRawBytes:    make(map[string][]byte),
		lastSigs:        make(map[string]string),
		state: persistedUpdaterState{
			CurrentVersion:  currentVer,
			CodexVersion:    codexVer,
			Channel:         channel,
			ProtocolVersion: defaultProtocolVer,
			State:           "confirmed",
		},
	}

	if m.pinnedPubKeyB64 != "" {
		if raw, err := decodeBase64Flex(m.pinnedPubKeyB64); err == nil && len(raw) == ed25519.PublicKeySize {
			m.pinnedPubKey = ed25519.PublicKey(raw)
		}
	}

	if err := m.loadState(); err != nil && homeDir != "" {
		if rawMeta, readErr := os.ReadFile(filepath.Join(homeDir, "current", "pack.json")); readErr == nil {
			var meta embeddedPackMeta
			if json.Unmarshal(rawMeta, &meta) == nil {
				if meta.PackVersion != "" {
					m.state.CurrentVersion = meta.PackVersion
				}
				if meta.PackSerial > 0 {
					m.state.PackSerial = meta.PackSerial
				}
				if meta.CodexVersion != "" {
					m.state.CodexVersion = meta.CodexVersion
				}
			}
		}
	}
	if m.state.CurrentVersion == "" && currentVer != "" {
		m.state.CurrentVersion = currentVer
	}
	if m.state.CodexVersion == "" && codexVer != "" {
		m.state.CodexVersion = codexVer
	}
	if m.state.Channel == "" {
		m.state.Channel = channel
	}
	if m.state.ProtocolVersion == 0 {
		m.state.ProtocolVersion = defaultProtocolVer
	}
	return m
}

// Status returns a point-in-time snapshot of the WorkPack updater status.
func (m *Manager) Status() PackStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	return PackStatus{
		CurrentVersion:   m.state.CurrentVersion,
		PreviousVersion:  m.state.PreviousVersion,
		CodexVersion:     m.state.CodexVersion,
		Channel:          m.state.Channel,
		PackSerial:       m.state.PackSerial,
		ProtocolVersion:  m.state.ProtocolVersion,
		State:            m.state.State,
		Tentative:        m.state.Tentative,
		AvailableVersion: m.state.AvailableVersion,
		LastError:        m.state.LastError,
	}
}

// CheckUpdate fetches workpack-manifest.json (optionally via mirrorPrefix),
// verifies Ed25519 signature (when pinnedPubKey is configured), checks
// expiration, anti-downgrade pack_serial, and bad-versions.json blacklist.
func (m *Manager) CheckUpdate(ctx context.Context, mirrorPrefix string) (*PackManifest, error) {
	manifestURL := applyMirrorPrefix(defaultManifestURL, mirrorPrefix)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, manifestURL, nil)
	if err != nil {
		return nil, fmt.Errorf("updater: build manifest request: %w", err)
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		m.setLastError(err.Error())
		return nil, fmt.Errorf("updater: fetch manifest: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		err = fmt.Errorf("updater: manifest HTTP %d", resp.StatusCode)
		m.setLastError(err.Error())
		return nil, err
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		m.setLastError(err.Error())
		return nil, fmt.Errorf("updater: read manifest: %w", err)
	}

	var manifest PackManifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		m.setLastError(err.Error())
		return nil, fmt.Errorf("updater: parse manifest: %w", err)
	}

	var verifiedSig string
	if len(m.pinnedPubKey) == ed25519.PublicKeySize {
		sigURL := manifestURL + ".sig"
		sigReq, err := http.NewRequestWithContext(ctx, http.MethodGet, sigURL, nil)
		if err != nil {
			return nil, err
		}
		sigResp, err := m.httpClient.Do(sigReq)
		if err != nil {
			m.setLastError(err.Error())
			return nil, fmt.Errorf("updater: fetch manifest signature: %w", err)
		}
		sigRaw, readErr := io.ReadAll(io.LimitReader(sigResp.Body, 4096))
		_ = sigResp.Body.Close()
		if readErr != nil || sigResp.StatusCode != http.StatusOK {
			err = fmt.Errorf("updater: missing required manifest signature (HTTP %d)", sigResp.StatusCode)
			m.setLastError(err.Error())
			return nil, err
		}
		verifiedSig = strings.TrimSpace(string(sigRaw))
		if err := m.verifySignature(raw, verifiedSig); err != nil {
			m.setLastError(err.Error())
			return nil, err
		}
	}

	if err := m.validateManifestPolicy(&manifest); err != nil {
		m.setLastError(err.Error())
		return nil, err
	}

	m.mu.Lock()
	cacheKey := manifestCacheKey(manifest.PackVersion, manifest.PackSerial)
	m.lastRawBytes[cacheKey] = raw
	if verifiedSig != "" {
		m.lastSigs[cacheKey] = verifiedSig
	}
	if manifest.PackVersion != "" && manifest.PackVersion != m.state.CurrentVersion {
		m.state.AvailableVersion = manifest.PackVersion
	} else {
		m.state.AvailableVersion = ""
	}
	m.state.LastError = ""
	_ = m.saveStateLocked()
	m.mu.Unlock()

	return &manifest, nil
}

// ApplyFromManifest validates manifest & signature, downloads the current
// platform's tarball into staging, and applies it atomically.
func (m *Manager) ApplyFromManifest(ctx context.Context, manifest PackManifest, sigB64 string, mirrorPrefix string) error {
	if err := m.validateManifestSignatureIfPinned(&manifest, sigB64); err != nil {
		m.failProgress(manifest.PackVersion, err)
		return err
	}
	if err := m.validateManifestPolicy(&manifest); err != nil {
		m.failProgress(manifest.PackVersion, err)
		return err
	}

	plat := currentPlatformKey()
	art, ok := manifest.Artifacts[plat]
	if !ok {
		err := fmt.Errorf("updater: manifest has no artifact for platform %q", plat)
		m.failProgress(manifest.PackVersion, err)
		return err
	}

	if err := m.ensureDirs(); err != nil {
		m.failProgress(manifest.PackVersion, err)
		return err
	}

	// Pre-flight disk check: ensure free space >= 3*artifact.Size + 64MB (if size > 0).
	if art.Size > 0 {
		if freeBytes, err := freeDiskBytes(m.homeDir); err == nil {
			required := uint64(art.Size)*3 + 64<<20
			if freeBytes < required {
				derr := fmt.Errorf("updater: insufficient disk space: need %d bytes, have %d bytes", required, freeBytes)
				m.failProgress(manifest.PackVersion, derr)
				return derr
			}
		}
	}

	downloadURL := applyMirrorPrefix(art.URL, mirrorPrefix)
	stagingPath := filepath.Join(m.homeDir, "staging", fmt.Sprintf("workpack-%s.tar.gz", sanitizeFileToken(manifest.PackVersion)))

	m.emitProgress(ProgressEvent{
		Stage:    "downloading",
		Progress: 0.05,
		Message:  "Downloading WorkPack " + manifest.PackVersion,
		Version:  manifest.PackVersion,
	})

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, downloadURL, nil)
	if err != nil {
		m.failProgress(manifest.PackVersion, err)
		return err
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		m.failProgress(manifest.PackVersion, err)
		return fmt.Errorf("updater: download tarball: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		err = fmt.Errorf("updater: download tarball HTTP %d", resp.StatusCode)
		m.failProgress(manifest.PackVersion, err)
		return err
	}

	f, err := os.OpenFile(stagingPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		m.failProgress(manifest.PackVersion, err)
		return err
	}

	totalSize := art.Size
	if totalSize <= 0 && resp.ContentLength > 0 {
		totalSize = resp.ContentLength
	}

	buf := make([]byte, 32*1024)
	var written int64
	lastReport := time.Now()
	for {
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := f.Write(buf[:n]); werr != nil {
				_ = f.Close()
				_ = os.Remove(stagingPath)
				m.failProgress(manifest.PackVersion, werr)
				return werr
			}
			written += int64(n)
			if totalSize > 0 && time.Since(lastReport) >= 150*time.Millisecond {
				frac := 0.05 + 0.55*(float64(written)/float64(totalSize))
				if frac > 0.60 {
					frac = 0.60
				}
				m.emitProgress(ProgressEvent{
					Stage:    "downloading",
					Progress: frac,
					Message:  fmt.Sprintf("Downloaded %d / %d bytes", written, totalSize),
					Version:  manifest.PackVersion,
				})
				lastReport = time.Now()
			}
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			_ = f.Close()
			_ = os.Remove(stagingPath)
			m.failProgress(manifest.PackVersion, rerr)
			return rerr
		}
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	defer os.Remove(stagingPath)

	return m.ApplyFromTarball(ctx, stagingPath, art.SHA256, &manifest, sigB64)
}

// ApplyFromTarball verifies SHA-256 and optional manifest policy/signature,
// extracts the release into $MEWHUB_HOME/releases/<ver>, drains active work,
// and atomically flips the current/previous symlinks into TENTATIVE trial mode.
func (m *Manager) ApplyFromTarball(
	ctx context.Context,
	tarballPath string,
	expectedSHA256 string,
	manifest *PackManifest,
	sigB64 string,
) error {
	targetVer := ""
	if manifest != nil {
		targetVer = manifest.PackVersion
		if err := m.validateManifestSignatureIfPinned(manifest, sigB64); err != nil {
			m.failProgress(targetVer, err)
			return err
		}
		if err := m.validateManifestPolicy(manifest); err != nil {
			m.failProgress(targetVer, err)
			return err
		}
	}

	if err := m.ensureDirs(); err != nil {
		m.failProgress(targetVer, err)
		return err
	}

	m.emitProgress(ProgressEvent{
		Stage:    "verifying",
		Progress: 0.65,
		Message:  "Verifying WorkPack SHA-256 checksum",
		Version:  targetVer,
	})

	actualSHA, err := fileSHA256Hex(tarballPath)
	if err != nil {
		m.failProgress(targetVer, err)
		return fmt.Errorf("updater: hash tarball: %w", err)
	}
	if expected := strings.ToLower(strings.TrimSpace(expectedSHA256)); expected != "" && actualSHA != expected {
		err = fmt.Errorf("updater: sha256 mismatch: expected %s, got %s", expected, actualSHA)
		m.failProgress(targetVer, err)
		return err
	}

	m.emitProgress(ProgressEvent{
		Stage:    "extracting",
		Progress: 0.75,
		Message:  "Extracting WorkPack release",
		Version:  targetVer,
	})

	tmpExtractDir, err := os.MkdirTemp(filepath.Join(m.homeDir, "staging"), "extract-*")
	if err != nil {
		m.failProgress(targetVer, err)
		return err
	}
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.RemoveAll(tmpExtractDir)
		}
	}()

	if err := extractTarGzSafe(tarballPath, tmpExtractDir); err != nil {
		m.failProgress(targetVer, err)
		return err
	}

	// Read embedded pack.json if present for version/codex metadata.
	var meta embeddedPackMeta
	if rawMeta, err := os.ReadFile(filepath.Join(tmpExtractDir, "pack.json")); err == nil {
		_ = json.Unmarshal(rawMeta, &meta)
	}
	if targetVer == "" {
		targetVer = meta.PackVersion
	}
	if targetVer == "" {
		targetVer = "local-" + actualSHA[:12]
	}
	if m.isBlacklisted(targetVer) {
		err := fmt.Errorf("updater: version %q is blacklisted in bad-versions.json", targetVer)
		m.failProgress(targetVer, err)
		return err
	}

	releaseDir := filepath.Join(m.homeDir, "releases", sanitizeFileToken(targetVer))
	_ = os.RemoveAll(releaseDir)
	if err := os.Rename(tmpExtractDir, releaseDir); err != nil {
		m.failProgress(targetVer, err)
		return fmt.Errorf("updater: move release into place: %w", err)
	}
	cleanupTmp = false

	m.emitProgress(ProgressEvent{
		Stage:    "draining",
		Progress: 0.85,
		Message:  "Draining active work sessions before switch",
		Version:  targetVer,
	})
	if m.onDrain != nil {
		if err := m.onDrain(ctx); err != nil {
			m.failProgress(targetVer, err)
			return fmt.Errorf("updater: drain failed: %w", err)
		}
	}

	m.emitProgress(ProgressEvent{
		Stage:    "switching",
		Progress: 0.92,
		Message:  "Atomically switching current symlink to " + targetVer,
		Version:  targetVer,
	})

	m.mu.Lock()
	currentLink := filepath.Join(m.homeDir, "current")
	prevLink := filepath.Join(m.homeDir, "previous")

	oldTarget, readLinkErr := os.Readlink(currentLink)
	oldVer := m.state.CurrentVersion
	if readLinkErr == nil && oldTarget != "" && oldTarget != releaseDir {
		if err := atomicSymlink(oldTarget, prevLink); err != nil {
			m.mu.Unlock()
			m.failProgress(targetVer, err)
			return fmt.Errorf("updater: update previous symlink: %w", err)
		}
	}
	if err := atomicSymlink(releaseDir, currentLink); err != nil {
		m.mu.Unlock()
		m.failProgress(targetVer, err)
		return fmt.Errorf("updater: update current symlink: %w", err)
	}

	m.state.PreviousVersion = oldVer
	m.state.CurrentVersion = targetVer
	if manifest != nil {
		if manifest.PackSerial > 0 {
			m.state.PackSerial = manifest.PackSerial
		}
		if manifest.CodexVersion != "" {
			m.state.CodexVersion = manifest.CodexVersion
		}
		if manifest.Compat.ProtocolVersion > 0 {
			m.state.ProtocolVersion = manifest.Compat.ProtocolVersion
		}
	} else if meta.PackSerial > 0 {
		m.state.PackSerial = meta.PackSerial
	}
	if meta.CodexVersion != "" {
		m.state.CodexVersion = meta.CodexVersion
	}
	m.state.Tentative = true
	m.state.TentativeCrashes = 0
	m.state.State = "tentative"
	m.state.AvailableVersion = ""
	m.state.LastError = ""
	m.state.UpdatedAt = time.Now().UnixMilli()
	_ = m.saveStateLocked()

	m.pruneOldReleasesLocked(currentLink, prevLink)
	m.mu.Unlock()

	m.emitProgress(ProgressEvent{
		Stage:    "completed",
		Progress: 1.0,
		Message:  "WorkPack " + targetVer + " activated in tentative trial mode",
		Version:  targetVer,
	})
	return nil
}

// HandleChunkUpload receives mobile-relayed WorkPack tarball chunks, verifies
// the final SHA-256 digest, and triggers ApplyFromTarball automatically upon
// receiving the final chunk.
func (m *Manager) HandleChunkUpload(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost && r.Method != http.MethodPut {
		writeUpdaterJSON(w, http.StatusMethodNotAllowed, map[string]any{"error": "method not allowed"})
		return
	}
	if err := m.ensureDirs(); err != nil {
		writeUpdaterJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}

	uploadID := strings.TrimSpace(r.Header.Get("X-Upload-Id"))
	if uploadID == "" {
		uploadID = strings.TrimSpace(r.URL.Query().Get("upload_id"))
	}
	if uploadID == "" {
		uploadID = fmt.Sprintf("up-%d", time.Now().UnixNano())
	}
	if !isSafeToken(uploadID) {
		writeUpdaterJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid upload_id"})
		return
	}

	offset, _ := strconv.ParseInt(firstNonEmpty(r.Header.Get("X-Chunk-Offset"), r.URL.Query().Get("offset")), 10, 64)
	totalSize, _ := strconv.ParseInt(firstNonEmpty(r.Header.Get("X-Total-Size"), r.URL.Query().Get("total_size")), 10, 64)
	expectedSHA := strings.TrimSpace(firstNonEmpty(r.Header.Get("X-Expected-SHA256"), r.URL.Query().Get("sha256")))
	finalizeParam := strings.ToLower(strings.TrimSpace(firstNonEmpty(r.Header.Get("X-Finalize"), r.URL.Query().Get("finalize"))))
	sigB64 := strings.TrimSpace(firstNonEmpty(r.Header.Get("X-Manifest-Sig"), r.URL.Query().Get("sig")))
	manifestB64 := strings.TrimSpace(r.Header.Get("X-Manifest-Base64"))

	if offset < 0 || totalSize > maxTarballSizeBytes {
		writeUpdaterJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid offset or total_size"})
		return
	}

	chunkData, err := io.ReadAll(io.LimitReader(r.Body, maxChunkSizeBytes+1))
	if err != nil {
		writeUpdaterJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if len(chunkData) > maxChunkSizeBytes {
		writeUpdaterJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "chunk exceeds maximum size"})
		return
	}

	partPath := filepath.Join(m.homeDir, "staging", "upload-"+uploadID+".part")

	m.uploadMu.Lock()
	f, err := os.OpenFile(partPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		m.uploadMu.Unlock()
		writeUpdaterJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if _, err := f.WriteAt(chunkData, offset); err != nil {
		_ = f.Close()
		m.uploadMu.Unlock()
		writeUpdaterJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	info, statErr := f.Stat()
	_ = f.Sync()
	_ = f.Close()
	m.uploadMu.Unlock()

	if statErr != nil {
		writeUpdaterJSON(w, http.StatusInternalServerError, map[string]any{"error": statErr.Error()})
		return
	}
	received := info.Size()

	shouldFinalize := finalizeParam == "1" || finalizeParam == "true" ||
		(totalSize > 0 && received >= totalSize) ||
		(totalSize == 0 && offset == 0 && finalizeParam == "" && expectedSHA != "")

	if !shouldFinalize {
		m.emitProgress(ProgressEvent{
			Stage:    "uploading",
			Progress: safeProgress(received, totalSize, 0.5),
			Message:  fmt.Sprintf("Received chunk (%d / %d bytes)", received, totalSize),
		})
		writeUpdaterJSON(w, http.StatusOK, map[string]any{
			"status":         "chunk_received",
			"upload_id":      uploadID,
			"received_bytes": received,
			"applied":        false,
		})
		return
	}

	defer os.Remove(partPath)

	var manifest *PackManifest
	if manifestB64 != "" {
		rawManifest, decErr := decodeBase64Flex(manifestB64)
		if decErr != nil {
			writeUpdaterJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid X-Manifest-Base64"})
			return
		}
		var pm PackManifest
		if err := json.Unmarshal(rawManifest, &pm); err != nil {
			writeUpdaterJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid manifest json"})
			return
		}
		manifest = &pm
		m.mu.Lock()
		m.lastRawBytes[manifestCacheKey(pm.PackVersion, pm.PackSerial)] = rawManifest
		m.mu.Unlock()
	}

	if err := m.ApplyFromTarball(r.Context(), partPath, expectedSHA, manifest, sigB64); err != nil {
		writeUpdaterJSON(w, http.StatusBadRequest, map[string]any{
			"error":          err.Error(),
			"upload_id":      uploadID,
			"received_bytes": received,
			"applied":        false,
		})
		return
	}

	writeUpdaterJSON(w, http.StatusOK, map[string]any{
		"status":         "applied",
		"upload_id":      uploadID,
		"received_bytes": received,
		"applied":        true,
		"pack_status":    m.Status(),
	})
}

// Rollback atomically switches the current symlink back to the previous release
// slot and returns the restored version name.
func (m *Manager) Rollback() (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.rollbackLocked("manual_rollback")
}

// MarkConfirmed promotes a TENTATIVE release to CONFIRMED after passing health
// checks / completing a real work turn.
func (m *Manager) MarkConfirmed() error {
	m.mu.Lock()
	defer m.mu.Unlock()

	m.state.Tentative = false
	m.state.TentativeCrashes = 0
	m.state.State = "confirmed"
	m.state.LastError = ""
	m.state.UpdatedAt = time.Now().UnixMilli()
	return m.saveStateLocked()
}

// RecordCrashAndMaybeRollback increments the crash counter during a TENTATIVE
// trial period. On reaching 2 crashes, it blacklists the broken version in
// bad-versions.json and automatically rolls back to the previous slot.
func (m *Manager) RecordCrashAndMaybeRollback() (bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if !m.state.Tentative {
		return false, nil
	}

	m.state.TentativeCrashes++
	m.state.UpdatedAt = time.Now().UnixMilli()
	if m.state.TentativeCrashes < tentativeCrashLimit {
		if err := m.saveStateLocked(); err != nil {
			return false, err
		}
		return false, nil
	}

	badVer := m.state.CurrentVersion
	if err := m.appendBadVersionLocked(badVer, "tentative_crash_limit"); err != nil {
		return false, err
	}
	if _, err := m.rollbackLocked("tentative_crash_rollback"); err != nil {
		return false, err
	}
	return true, nil
}

func (m *Manager) rollbackLocked(reason string) (string, error) {
	prevLink := filepath.Join(m.homeDir, "previous")
	currentLink := filepath.Join(m.homeDir, "current")

	prevTarget, err := os.Readlink(prevLink)
	if err != nil {
		return "", fmt.Errorf("updater: no previous release symlink available: %w", err)
	}
	if _, statErr := os.Stat(prevTarget); statErr != nil {
		return "", fmt.Errorf("updater: previous release target %q missing: %w", prevTarget, statErr)
	}

	if err := atomicSymlink(prevTarget, currentLink); err != nil {
		return "", fmt.Errorf("updater: flip current symlink on rollback: %w", err)
	}

	restoredVer := m.state.PreviousVersion
	if restoredVer == "" {
		restoredVer = filepath.Base(prevTarget)
	}

	m.state.CurrentVersion = restoredVer
	m.state.Tentative = false
	m.state.TentativeCrashes = 0
	m.state.State = "rolled_back"
	m.state.LastError = reason
	m.state.UpdatedAt = time.Now().UnixMilli()
	if err := m.saveStateLocked(); err != nil {
		return restoredVer, err
	}
	return restoredVer, nil
}

func (m *Manager) validateManifestPolicy(manifest *PackManifest) error {
	if manifest == nil {
		return errors.New("updater: manifest is nil")
	}
	if strings.TrimSpace(manifest.PackVersion) == "" {
		return errors.New("updater: manifest missing pack_version")
	}
	if manifest.ExpiresAt != "" {
		exp, err := time.Parse(time.RFC3339, manifest.ExpiresAt)
		if err != nil {
			return fmt.Errorf("updater: invalid manifest expires_at %q: %w", manifest.ExpiresAt, err)
		}
		if time.Now().UTC().After(exp) {
			return fmt.Errorf("updater: manifest expired at %s", manifest.ExpiresAt)
		}
	}
	m.mu.Lock()
	curSerial := m.state.PackSerial
	m.mu.Unlock()
	if curSerial > 0 && manifest.PackSerial > 0 && manifest.PackSerial < curSerial {
		return fmt.Errorf("updater: downgrade rejected (manifest serial %d < current %d)", manifest.PackSerial, curSerial)
	}
	if m.isBlacklisted(manifest.PackVersion) {
		return fmt.Errorf("updater: version %q is blacklisted in bad-versions.json", manifest.PackVersion)
	}
	return nil
}

func (m *Manager) validateManifestSignatureIfPinned(manifest *PackManifest, sigB64 string) error {
	if len(m.pinnedPubKey) != ed25519.PublicKeySize {
		return nil
	}
	cacheKey := manifestCacheKey(manifest.PackVersion, manifest.PackSerial)
	m.mu.Lock()
	raw := m.lastRawBytes[cacheKey]
	cachedSig := m.lastSigs[cacheKey]
	m.mu.Unlock()

	sigB64 = strings.TrimSpace(sigB64)
	if sigB64 == "" {
		sigB64 = cachedSig
	}
	if sigB64 == "" {
		return errors.New("updater: pinned public key requires manifest signature")
	}
	if len(raw) > 0 {
		if err := m.verifySignature(raw, sigB64); err == nil {
			return nil
		}
	}
	canonical, err := json.Marshal(manifest)
	if err != nil {
		return err
	}
	return m.verifySignature(canonical, sigB64)
}

func (m *Manager) verifySignature(payload []byte, sigB64 string) error {
	sigBytes, err := decodeBase64Flex(sigB64)
	if err != nil {
		return fmt.Errorf("updater: decode signature: %w", err)
	}
	if len(sigBytes) != ed25519.SignatureSize {
		return errors.New("updater: invalid Ed25519 signature length")
	}
	if !ed25519.Verify(m.pinnedPubKey, payload, sigBytes) {
		return errors.New("updater: Ed25519 manifest signature verification failed")
	}
	return nil
}

func (m *Manager) isBlacklisted(version string) bool {
	if version == "" || m.homeDir == "" {
		return false
	}
	entries := m.loadBadVersions()
	for _, e := range entries {
		if e.Version == version {
			return true
		}
	}
	return false
}

func (m *Manager) loadBadVersions() []BadVersionEntry {
	path := filepath.Join(m.homeDir, "state", badVersionsFileName)
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var list []BadVersionEntry
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil
	}
	return list
}

func (m *Manager) appendBadVersionLocked(version, reason string) error {
	if err := m.ensureDirs(); err != nil {
		return err
	}
	list := m.loadBadVersions()
	for _, e := range list {
		if e.Version == version {
			return nil
		}
	}
	list = append(list, BadVersionEntry{
		Version:    version,
		Reason:     reason,
		RecordedAt: time.Now().UnixMilli(),
	})
	raw, err := json.MarshalIndent(list, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteFile(filepath.Join(m.homeDir, "state", badVersionsFileName), raw, 0o600)
}

func (m *Manager) pruneOldReleasesLocked(currentLink, prevLink string) {
	relRoot := filepath.Join(m.homeDir, "releases")
	entries, err := os.ReadDir(relRoot)
	if err != nil {
		return
	}
	keep := map[string]bool{}
	if t, err := os.Readlink(currentLink); err == nil {
		keep[filepath.Clean(t)] = true
	}
	if t, err := os.Readlink(prevLink); err == nil {
		keep[filepath.Clean(t)] = true
	}
	var names []string
	for _, e := range entries {
		if e.IsDir() {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names)
	for _, name := range names {
		full := filepath.Clean(filepath.Join(relRoot, name))
		if keep[full] {
			continue
		}
		_ = os.RemoveAll(full)
	}
}

func (m *Manager) ensureDirs() error {
	if m.homeDir == "" {
		return errors.New("updater: homeDir is empty")
	}
	for _, sub := range []string{"releases", "staging", "state"} {
		if err := os.MkdirAll(filepath.Join(m.homeDir, sub), 0o755); err != nil {
			return err
		}
	}
	return nil
}

func (m *Manager) loadState() error {
	if m.homeDir == "" {
		return nil
	}
	path := filepath.Join(m.homeDir, "state", updaterStateFileName)
	raw, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	var st persistedUpdaterState
	if err := json.Unmarshal(raw, &st); err != nil {
		return err
	}
	m.state = st
	return nil
}

func (m *Manager) saveStateLocked() error {
	if m.homeDir == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Join(m.homeDir, "state"), 0o755); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(m.state, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteFile(filepath.Join(m.homeDir, "state", updaterStateFileName), raw, 0o600)
}

func (m *Manager) setLastError(msg string) {
	m.mu.Lock()
	m.state.LastError = msg
	m.state.UpdatedAt = time.Now().UnixMilli()
	_ = m.saveStateLocked()
	m.mu.Unlock()
}

func (m *Manager) emitProgress(ev ProgressEvent) {
	if m.onProgress != nil {
		m.onProgress(ev)
	}
}

func (m *Manager) failProgress(version string, err error) {
	if err == nil {
		return
	}
	m.setLastError(err.Error())
	m.emitProgress(ProgressEvent{
		Stage:   "failed",
		Message: "WorkPack update failed",
		Version: version,
		Error:   err.Error(),
	})
}

func currentPlatformKey() string {
	arch := runtime.GOARCH
	switch arch {
	case "amd64":
		arch = "x86_64"
	case "arm64":
		arch = "arm64"
	}
	return runtime.GOOS + "-" + arch
}

func applyMirrorPrefix(rawURL, mirrorPrefix string) string {
	mp := strings.TrimSpace(mirrorPrefix)
	if mp == "" {
		return rawURL
	}
	if strings.Contains(mp, "{url}") {
		return strings.ReplaceAll(mp, "{url}", rawURL)
	}
	// Loopback or direct test server mirrors serve files directly at /<filename>.
	if strings.HasPrefix(mp, "http://127.0.0.1") || strings.HasPrefix(mp, "http://localhost") {
		if idx := strings.LastIndex(rawURL, "/"); idx >= 0 {
			return strings.TrimRight(mp, "/") + rawURL[idx:]
		}
		return mp
	}
	return strings.TrimRight(mp, "/") + "/" + rawURL
}

func extractTarGzSafe(tarballPath, destDir string) error {
	f, err := os.Open(tarballPath)
	if err != nil {
		return err
	}
	defer f.Close()

	gz, err := gzip.NewReader(f)
	if err != nil {
		return fmt.Errorf("updater: open gzip: %w", err)
	}
	defer gz.Close()

	cleanDest := filepath.Clean(destDir)
	tr := tar.NewReader(gz)
	var totalExtracted int64

	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return fmt.Errorf("updater: read tar header: %w", err)
		}

		name := filepath.Clean(strings.TrimPrefix(hdr.Name, "./"))
		if name == "." || name == "" {
			continue
		}
		if filepath.IsAbs(name) || strings.HasPrefix(name, "..") || strings.Contains(name, string(filepath.Separator)+"..") {
			return fmt.Errorf("updater: unsafe tar entry path %q", hdr.Name)
		}
		target := filepath.Join(cleanDest, name)
		if !strings.HasPrefix(target, cleanDest+string(filepath.Separator)) && target != cleanDest {
			return fmt.Errorf("updater: tar path escapes destination %q", hdr.Name)
		}

		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			mode := os.FileMode(hdr.Mode) & 0o777
			if mode == 0 {
				mode = 0o644
			}
			out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
			if err != nil {
				return err
			}
			n, copyErr := io.Copy(out, io.LimitReader(tr, maxTarballSizeBytes))
			closeErr := out.Close()
			if copyErr != nil {
				return copyErr
			}
			if closeErr != nil {
				return closeErr
			}
			totalExtracted += n
			if totalExtracted > maxTarballSizeBytes {
				return errors.New("updater: extracted archive exceeds maximum size limit")
			}
		case tar.TypeSymlink:
			linkTarget := filepath.Clean(hdr.Linkname)
			if filepath.IsAbs(linkTarget) || strings.HasPrefix(linkTarget, "..") {
				return fmt.Errorf("updater: unsafe symlink target %q", hdr.Linkname)
			}
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			_ = os.Remove(target)
			if err := os.Symlink(linkTarget, target); err != nil {
				return err
			}
		}
	}
	return nil
}

func atomicSymlink(target, linkPath string) error {
	dir := filepath.Dir(linkPath)
	tmpLink := filepath.Join(dir, fmt.Sprintf(".%s.tmp.%d", filepath.Base(linkPath), time.Now().UnixNano()))
	_ = os.Remove(tmpLink)
	if err := os.Symlink(target, tmpLink); err != nil {
		return err
	}
	if err := os.Rename(tmpLink, linkPath); err != nil {
		_ = os.Remove(tmpLink)
		return err
	}
	return nil
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".mewhub-upd-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func fileSHA256Hex(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func decodeBase64Flex(s string) ([]byte, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, errors.New("empty base64")
	}
	norm := strings.NewReplacer("-", "+", "_", "/").Replace(s)
	norm = strings.TrimRight(norm, "=")
	return base64.RawStdEncoding.DecodeString(norm)
}

func manifestCacheKey(ver string, serial int64) string {
	return fmt.Sprintf("%s:%d", ver, serial)
}

func sanitizeFileToken(s string) string {
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	if b.Len() == 0 {
		return "release"
	}
	return b.String()
}

func isSafeToken(s string) bool {
	if len(s) == 0 || len(s) > 128 {
		return false
	}
	for _, r := range s {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_') {
			return false
		}
	}
	return true
}

func firstNonEmpty(a, b string) string {
	if strings.TrimSpace(a) != "" {
		return a
	}
	return b
}

func safeProgress(received, total int64, capFrac float64) float64 {
	if total <= 0 {
		return 0.1
	}
	p := (float64(received) / float64(total)) * capFrac
	if p > capFrac {
		return capFrac
	}
	return p
}

func writeUpdaterJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
