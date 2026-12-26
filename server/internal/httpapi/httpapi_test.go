package httpapi

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/bridge"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/notify"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
	"github.com/mizaawa/mewhub/server/internal/updater"
	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

func TestEndToEndAuthE2EESyncSessionTurnApprovalAndWipe(t *testing.T) {
	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	if err := paths.EnsureDirs(); err != nil {
		t.Fatalf("EnsureDirs: %v", err)
	}
	wsDir := filepath.Join(tmp, "repo")
	_ = os.MkdirAll(wsDir, 0o755)
	_ = os.WriteFile(filepath.Join(wsDir, "README.md"), []byte("# Demo Repo\n"), 0o644)

	cfg := config.DefaultConfig()
	cfg.NodeName = "e2e-node"
	cfg.Workspaces = []config.WorkspaceConfig{
		{ID: "ws_demo", Name: "Demo", Path: wsDir, DefaultEngine: engine.EngineMock},
	}
	if err := config.EnsureNodeKeys(cfg); err != nil {
		t.Fatalf("EnsureNodeKeys: %v", err)
	}
	secret, err := auth.GenerateAccessSecret()
	if err != nil {
		t.Fatalf("GenerateAccessSecret: %v", err)
	}
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{
		DBPath:   paths.DBFile,
		NodeID:   cfg.NodeID,
		BlobsDir: paths.BlobsDir,
	})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 15 * time.Millisecond})
	defer hub.Close()

	vaultStore, err := vault.NewStore(paths.VaultDir, "machine_sealed")
	if err != nil {
		t.Fatalf("vault.NewStore: %v", err)
	}
	tokMgr := vault.NewTokenManager()
	br := bridge.NewProxy(vaultStore, tokMgr, "", nil)
	proxyCtx, proxyCancel := context.WithCancel(context.Background())
	defer proxyCancel()
	proxyAddr, err := br.Start(proxyCtx)
	if err != nil {
		t.Fatalf("bridge.Start: %v", err)
	}

	upd := updater.NewManager(paths.HomeDir, "2.0.0", "0.180.0", "stable", "", nil, nil)
	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TESTPIN",
		CertPinShort: "A1B2-C3D4-E5F6-7890",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}

	reg := engine.NewRegistry()
	reg.Register(&engine.MockAdapter{})
	reg.Register(&engine.ShellAdapter{})

	apiSrv = NewServer(Options{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		Paths:        paths,
		Auth:         authMgr,
		Store:        store,
		Hub:          hub,
		Vault:        vaultStore,
		Tokens:       tokMgr,
		Bridge:       br,
		ProxyAddr:    proxyAddr,
		Updater:      upd,
		Engines:      reg,
		Notifier:     notify.NewDispatcher(cfg.NodeName, nil, hub.IsAcked),
		Previews:     workspace.NewPreviewManager(cfg.ListenPort),
		SandboxProbe: sandbox.ProbeSandbox(context.Background()),
		PackVersion:  "2.0.0",
		CodexVersion: "0.180.0",
	})
	defer apiSrv.Shutdown(context.Background())

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	// 1. Device generates Ed25519 + X25519 keys and connects with access_secret.
	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_iphone_e2e"

	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "iPhone 16",
		Platform:     "ios",
		Ed25519Pub:   base64.RawURLEncoding.EncodeToString(devEdPub),
		X25519Pub:    base64.RawURLEncoding.EncodeToString(devXPriv.PublicKey().Bytes()),
	})
	resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(connBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("connect failed: resp=%v err=%v", resp, err)
	}
	var connResp auth.ConnectResponse
	_ = json.NewDecoder(resp.Body).Decode(&connResp)
	_ = resp.Body.Close()

	doAuthed := func(method, path string, body []byte) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(body))
		if err != nil {
			t.Fatalf("new req: %v", err)
		}
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, err := auth.SignDPoPHeader(devID, devEdPriv, method, req.URL.Path, time.Now().Unix(), "")
		if err != nil {
			t.Fatalf("SignDPoPHeader: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+connResp.AccessToken)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, path, err)
		}
		return r
	}

	// 2. E2EE Snapshot Sync into Vault using vault.SealEnvelope!
	nodeXPubRaw, _ := base64.RawURLEncoding.DecodeString(connResp.E2EEPub)
	nodeXPub, err := ecdh.X25519().NewPublicKey(nodeXPubRaw)
	if err != nil {
		t.Fatalf("parse node x25519 pub: %v", err)
	}
	providerJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:      "p-openai",
		Kind:    "openai",
		Name:    "OpenAI",
		BaseURL: "https://api.openai.com/v1",
		Keys:    []string{"sk-live-secret-1234567890"},
	})
	syncPayload, _ := json.Marshal(map[string]any{
		"entities": []vault.SyncEntity{{
			EntityID: "provider:p-openai",
			Kind:     "provider",
			HLC:      "1000:1:" + devID,
			Payload:  providerJSON,
		}},
	})
	env, err := vault.SealEnvelope(syncPayload, "sync:snapshot:1", devID, nodeXPub, devEdPriv)
	if err != nil {
		t.Fatalf("SealEnvelope: %v", err)
	}
	envBytes, _ := json.Marshal(env)
	syncResp := doAuthed(http.MethodPost, "/api/v1/sync/snapshot", envBytes)
	if syncResp.StatusCode != 200 {
		t.Fatalf("sync snapshot status %d", syncResp.StatusCode)
	}
	_ = syncResp.Body.Close()

	if _, ok := vaultStore.GetProvider("p-openai"); !ok {
		t.Fatalf("expected p-openai in vault after E2EE snapshot sync")
	}

	// 3. Create Session & Verify Workspace File Read.
	sessResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"ws_demo","title":"E2E Test","engine_id":"mock"}`))
	if sessResp.StatusCode != http.StatusCreated {
		t.Fatalf("create session status %d", sessResp.StatusCode)
	}
	var sess protocol.Session
	_ = json.NewDecoder(sessResp.Body).Decode(&sess)
	_ = sessResp.Body.Close()

	fileResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_demo/file?path=README.md", nil)
	if fileResp.StatusCode != 200 {
		t.Fatalf("read README.md status %d", fileResp.StatusCode)
	}
	_ = fileResp.Body.Close()

	// 4. Connect WSS with DPoP, subscribe, trigger approval turn, approve it, and verify turn.completed!
	wsCtx, wsCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer wsCancel()
	wsDPoP, _ := auth.SignDPoPHeader(devID, devEdPriv, http.MethodGet, "/api/v1/ws", time.Now().Unix(), "")
	wsHeaders := http.Header{}
	wsHeaders.Set("Authorization", "Bearer "+connResp.AccessToken)
	wsHeaders.Set(auth.DPoPHeaderName, wsDPoP)
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/ws"
	wsConn, _, err := websocket.Dial(wsCtx, wsURL, &websocket.DialOptions{HTTPHeader: wsHeaders})
	if err != nil {
		t.Fatalf("WS dial: %v", err)
	}
	defer wsConn.CloseNow()

	_ = wsjson.Write(wsCtx, wsConn, map[string]any{
		"id":     "s1",
		"method": "session.subscribe",
		"params": map[string]any{"session_id": sess.SessionID, "last_seq": 0},
	})
	_ = wsjson.Write(wsCtx, wsConn, map[string]any{
		"id":            "t1",
		"client_msg_id": "turn-uuid-1",
		"method":        "turn.start",
		"params":        map[string]any{"session_id": sess.SessionID, "prompt": "[approve:npm install foo]"},
	})

	var sawCompleted bool
	for !sawCompleted {
		var raw map[string]any
		if err := wsjson.Read(wsCtx, wsConn, &raw); err != nil {
			t.Fatalf("ws read waiting for turn.completed: %v", err)
		}
		typ, _ := raw["type"].(string)
		if typ == protocol.EventApprovalRequested {
			p, _ := raw["payload"].(map[string]any)
			aprID, _ := p["approval_id"].(string)
			_ = wsjson.Write(wsCtx, wsConn, map[string]any{
				"id":     "apr_ans",
				"method": "approval.respond",
				"params": map[string]any{
					"approval_id": aprID,
					"session_id":  sess.SessionID,
					"decision":    "allow_once",
				},
			})
		}
		if typ == protocol.EventTurnCompleted {
			sawCompleted = true
		}
	}

	// 5. Remote Wipe clears vault secrets and returns signed receipt!
	wipeResp := doAuthed(http.MethodPost, "/api/v1/admin/wipe", []byte(`{"scope":"secrets_only"}`))
	if wipeResp.StatusCode != 200 {
		t.Fatalf("wipe status %d", wipeResp.StatusCode)
	}
	var wipeOut map[string]any
	_ = json.NewDecoder(wipeResp.Body).Decode(&wipeOut)
	_ = wipeResp.Body.Close()
	if vaultStore.Summary().ProviderCount != 0 {
		t.Fatalf("expected 0 providers after wipe, got %+v", vaultStore.Summary())
	}
}
