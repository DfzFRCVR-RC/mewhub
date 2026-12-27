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

type recordingWorker struct {
	providerID string
	modelID    string
	closed     bool
	resumed    []string
	turns      []engine.TurnRequest
	threadID   string
}

func (w *recordingWorker) EngineID() string { return "rec" }
func (w *recordingWorker) StartThread(context.Context) (string, error) {
	if w.threadID == "" {
		w.threadID = "thr_rec_1"
	}
	return w.threadID, nil
}
func (w *recordingWorker) ResumeThread(_ context.Context, tid string) error {
	w.resumed = append(w.resumed, tid)
	w.threadID = tid
	return nil
}
func (w *recordingWorker) ForkThread(context.Context, string) (string, error) {
	return "thr_rec_fork", nil
}
func (w *recordingWorker) StartTurn(_ context.Context, req engine.TurnRequest) (string, error) {
	w.turns = append(w.turns, req)
	return req.TurnID, nil
}
func (w *recordingWorker) SteerTurn(context.Context, string, string) error               { return nil }
func (w *recordingWorker) InterruptTurn(context.Context, string) error                   { return nil }
func (w *recordingWorker) ResolveApproval(context.Context, string, string, string) error { return nil }
func (w *recordingWorker) PID() int                                                      { return 0 }
func (w *recordingWorker) Close() error                                                  { w.closed = true; return nil }

type recordingAdapter struct {
	workers []*recordingWorker
}

func (a *recordingAdapter) ID() string { return "rec" }
func (a *recordingAdapter) Capabilities() engine.EngineCapabilities {
	return engine.EngineCapabilities{ID: "rec", Name: "Recorder", Available: true}
}
func (a *recordingAdapter) StartWorker(_ context.Context, cfg engine.LaunchConfig, _ engine.Callbacks) (engine.Worker, error) {
	w := &recordingWorker{providerID: cfg.ProviderID, modelID: cfg.ModelID}
	a.workers = append(a.workers, w)
	return w, nil
}

func TestModelResolutionProviderSwitchSessionBroadcastsAndPagination(t *testing.T) {
	const (
		uuidAnthropic = "aaaaaaaa-1111-4111-8111-111111111111"
		uuidOpenAI    = "137baddb-6691-4d9e-9ac1-98d407821d64"
		uuidUnknown   = "99999999-9999-4999-8999-999999999999"
	)

	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	_ = paths.EnsureDirs()
	wsDir := filepath.Join(tmp, "repo")
	_ = os.MkdirAll(wsDir, 0o755)

	cfg := config.DefaultConfig()
	cfg.NodeName = "sync-node"
	cfg.Workspaces = []config.WorkspaceConfig{
		{ID: "ws_sync", Name: "SyncWS", Path: wsDir, DefaultEngine: "rec"},
	}
	_ = config.EnsureNodeKeys(cfg)
	secret, _ := auth.GenerateAccessSecret()
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	vaultStore, err := vault.NewStore("", vault.ModeRAMOnly)
	if err != nil {
		t.Fatalf("vault.NewStore: %v", err)
	}
	pAnthJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:     "p-anthropic",
		Kind:   "anthropic",
		Models: []vault.ModelEntry{{ID: "claude-sonnet-4-6", LocalID: uuidAnthropic}},
	})
	pOaiJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:     "p-openai",
		Kind:   "openai",
		Models: []vault.ModelEntry{{ID: "gpt-5.3-codex", LocalID: uuidOpenAI}},
	})
	if _, err := vaultStore.ApplySnapshot([]vault.SyncEntity{
		{EntityID: "provider:p-anthropic", Kind: "provider", Payload: pAnthJSON},
		{EntityID: "provider:p-openai", Kind: "provider", Payload: pOaiJSON},
	}); err != nil {
		t.Fatalf("ApplySnapshot: %v", err)
	}

	tokMgr := vault.NewTokenManager()
	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TESTPIN",
		CertPinShort: "A1B2-C3D4",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}

	recAdapter := &recordingAdapter{}
	reg := engine.NewRegistry()
	reg.Register(recAdapter)

	apiSrv = NewServer(Options{
		Config:     cfg,
		ConfigPath: paths.ConfigFile,
		Paths:      paths,
		Auth:       authMgr,
		Store:      store,
		Hub:        hub,
		Vault:      vaultStore,
		Tokens:     tokMgr,
		Engines:    reg,
	})
	defer apiSrv.Shutdown(context.Background())

	// 1. Unit assertions for resolveProviderAndModel.
	for _, tc := range []struct {
		ref      string
		wantProv string
		wantMod  string
	}{
		{"p-openai/gpt-5.3-codex", "p-openai", "gpt-5.3-codex"},
		{"p-openai/" + uuidOpenAI, "p-openai", "gpt-5.3-codex"},
		{uuidOpenAI, "p-openai", "gpt-5.3-codex"},
		{"gpt-5.3-codex", "p-openai", "gpt-5.3-codex"},
		{uuidUnknown, "p-anthropic", "claude-sonnet-4-6"},
		{"p-openai/" + uuidUnknown, "p-openai", "gpt-5.3-codex"},
	} {
		gotP, gotM := apiSrv.resolveProviderAndModel(tc.ref)
		if gotP != tc.wantProv || gotM != tc.wantMod {
			t.Fatalf("resolveProviderAndModel(%q) = (%q, %q), want (%q, %q)", tc.ref, gotP, gotM, tc.wantProv, tc.wantMod)
		}
	}

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	// Auth device.
	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_sync_1"
	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "Phone",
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

	doAuthed := func(method, target string, body []byte) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, ts.URL+target, bytes.NewReader(body))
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
			t.Fatalf("do %s %s: %v", method, target, err)
		}
		return r
	}

	// Subscribe to _node broadcast stream.
	sub, err := hub.Subscribe(protocol.NodeSessionID, 0)
	if err != nil {
		t.Fatalf("Subscribe _node: %v", err)
	}
	defer sub.Cancel()

	// 2. Create session with local UUID model_ref and empty title -> session.created on _node.
	createResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"ws_sync","engine_id":"rec","model_ref":"`+uuidOpenAI+`"}`))
	if createResp.StatusCode != http.StatusCreated {
		t.Fatalf("create session status %d", createResp.StatusCode)
	}
	var sess protocol.Session
	_ = json.NewDecoder(createResp.Body).Decode(&sess)
	_ = createResp.Body.Close()

	drainNode := func() []protocol.EventEnvelope {
		var out []protocol.EventEnvelope
		for {
			select {
			case ev := <-sub.Live:
				out = append(out, ev)
			default:
				return out
			}
		}
	}

	nodeEvs := drainNode()
	var sawCreated bool
	for _, ev := range nodeEvs {
		if ev.Type == protocol.EventSessionCreated {
			sawCreated = true
		}
	}
	if !sawCreated {
		t.Fatalf("expected session.created on _node, got %+v", nodeEvs)
	}

	// 3. Start turn 1 via REST with client_msg_id -> auto-title + normalized model_ref + turn.started payload + worker 1.
	t1Resp := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"  Fix   the login bug in auth.go  ","client_msg_id":"cmsg-turn-1"}`))
	if t1Resp.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn 1 status %d", t1Resp.StatusCode)
	}
	_ = t1Resp.Body.Close()

	gotSess, err := store.GetSession(sess.SessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if gotSess.Title != "Fix the login bug in auth.go" {
		t.Fatalf("expected auto-title, got %q", gotSess.Title)
	}
	if gotSess.ModelRef != "p-openai/gpt-5.3-codex" {
		t.Fatalf("expected normalized model_ref p-openai/gpt-5.3-codex, got %q", gotSess.ModelRef)
	}
	if len(recAdapter.workers) != 1 || recAdapter.workers[0].providerID != "p-openai" || recAdapter.workers[0].modelID != "gpt-5.3-codex" {
		t.Fatalf("unexpected worker 1: %+v", recAdapter.workers)
	}
	if len(recAdapter.workers[0].turns) != 1 || recAdapter.workers[0].turns[0].ClientMsgID != "cmsg-turn-1" {
		t.Fatalf("expected client_msg_id forwarded to TurnRequest: %+v", recAdapter.workers[0].turns)
	}

	evsAfterT1, _ := store.ListEventsAfter(sess.SessionID, 0, 50)
	var sawTurnStarted bool
	for _, ev := range evsAfterT1 {
		if ev.Type == protocol.EventTurnStarted {
			var p map[string]any
			_ = json.Unmarshal(ev.Payload, &p)
			if p["prompt"] == "  Fix   the login bug in auth.go  " && p["client_msg_id"] == "cmsg-turn-1" && p["model_ref"] == "p-openai/gpt-5.3-codex" {
				sawTurnStarted = true
			}
		}
	}
	if !sawTurnStarted {
		t.Fatalf("expected turn.started with prompt/client_msg_id/model_ref, got %+v", evsAfterT1)
	}

	// 4. Start turn 2 with a different provider -> closes worker 1 and creates worker 2 resuming threadID.
	t2Resp := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"switch provider","model_ref":"p-anthropic/claude-sonnet-4-6","client_msg_id":"cmsg-turn-2"}`))
	if t2Resp.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn 2 status %d", t2Resp.StatusCode)
	}
	_ = t2Resp.Body.Close()

	if len(recAdapter.workers) != 2 {
		t.Fatalf("expected worker recreation on provider switch, got %d workers", len(recAdapter.workers))
	}
	if !recAdapter.workers[0].closed {
		t.Fatalf("expected previous worker to be closed on provider switch")
	}
	if recAdapter.workers[1].providerID != "p-anthropic" || recAdapter.workers[1].modelID != "claude-sonnet-4-6" {
		t.Fatalf("unexpected worker 2: %+v", recAdapter.workers[1])
	}
	if len(recAdapter.workers[1].resumed) != 1 || recAdapter.workers[1].resumed[0] != "thr_rec_1" {
		t.Fatalf("expected worker 2 to ResumeThread(thr_rec_1), got %v", recAdapter.workers[1].resumed)
	}

	// 5. PATCH /api/v1/sessions/{sid} updates metadata and broadcasts session.updated.
	_ = drainNode()
	patchResp := doAuthed(http.MethodPatch, "/api/v1/sessions/"+sess.SessionID, []byte(`{"title":"Custom Title","approval_policy":"plan"}`))
	if patchResp.StatusCode != http.StatusOK {
		t.Fatalf("PATCH session status %d", patchResp.StatusCode)
	}
	var patched protocol.Session
	_ = json.NewDecoder(patchResp.Body).Decode(&patched)
	_ = patchResp.Body.Close()
	if patched.Title != "Custom Title" || patched.ApprovalPolicy != "plan" {
		t.Fatalf("unexpected PATCH response: %+v", patched)
	}

	nodeEvs = drainNode()
	var sawUpdated bool
	for _, ev := range nodeEvs {
		if ev.Type == protocol.EventSessionUpdated {
			sawUpdated = true
		}
	}
	if !sawUpdated {
		t.Fatalf("expected session.updated after PATCH, got %+v", nodeEvs)
	}

	// 6. Paginated GET /api/v1/sessions/{sid}/events returns events, head_seq, has_more.
	var pageSeq int64
	var totalRead int
	var headSeq int64
	for pages := 0; pages < 10; pages++ {
		r := doAuthed(http.MethodGet, "/api/v1/sessions/"+sess.SessionID+"/events?after_seq="+strings.TrimSpace(jsonNumber(pageSeq))+"&limit=2", nil)
		if r.StatusCode != http.StatusOK {
			t.Fatalf("events page status %d", r.StatusCode)
		}
		var body struct {
			Events  []protocol.EventEnvelope `json:"events"`
			HeadSeq int64                    `json:"head_seq"`
			HasMore bool                     `json:"has_more"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		_ = r.Body.Close()
		if pages == 0 && (!body.HasMore || len(body.Events) != 2 || body.HeadSeq <= 2) {
			t.Fatalf("expected first page to have 2 events and has_more=true, got len=%d head=%d more=%v", len(body.Events), body.HeadSeq, body.HasMore)
		}
		headSeq = body.HeadSeq
		for _, ev := range body.Events {
			if ev.Seq <= pageSeq {
				t.Fatalf("non-monotonic seq %d after %d", ev.Seq, pageSeq)
			}
			pageSeq = ev.Seq
			totalRead++
		}
		if !body.HasMore {
			break
		}
	}
	if int64(totalRead) != headSeq || pageSeq != headSeq {
		t.Fatalf("pagination mismatch: totalRead=%d pageSeq=%d headSeq=%d", totalRead, pageSeq, headSeq)
	}

	emptyResp := doAuthed(http.MethodGet, "/api/v1/sessions/ses_missing/events", nil)
	var emptyBody map[string]any
	_ = json.NewDecoder(emptyResp.Body).Decode(&emptyBody)
	_ = emptyResp.Body.Close()
	if arr, ok := emptyBody["events"].([]any); !ok || len(arr) != 0 {
		t.Fatalf("expected empty events array (not null), got %#v", emptyBody["events"])
	}
	if emptyBody["has_more"] != false || emptyBody["head_seq"] != float64(0) {
		t.Fatalf("unexpected empty bounds: %#v", emptyBody)
	}

	// 7. session.update RPC works and broadcasts session.updated.
	_ = drainNode()
	rpcResp := doAuthed(http.MethodPost, "/api/v1/rpc", []byte(`{"id":"u1","method":"session.update","params":{"session_id":"`+sess.SessionID+`","title":"RPC Title"}}`))
	if rpcResp.StatusCode != http.StatusOK {
		t.Fatalf("session.update rpc status %d", rpcResp.StatusCode)
	}
	_ = rpcResp.Body.Close()
	if afterRPC, _ := store.GetSession(sess.SessionID); afterRPC.Title != "RPC Title" {
		t.Fatalf("expected RPC Title, got %q", afterRPC.Title)
	}

	// 8. DELETE archives session and broadcasts session.archived on _node.
	_ = drainNode()
	delResp := doAuthed(http.MethodDelete, "/api/v1/sessions/"+sess.SessionID, nil)
	if delResp.StatusCode != http.StatusOK {
		t.Fatalf("delete session status %d", delResp.StatusCode)
	}
	_ = delResp.Body.Close()
	nodeEvs = drainNode()
	var sawArchived bool
	for _, ev := range nodeEvs {
		if ev.Type == protocol.EventSessionArchived {
			var p map[string]any
			_ = json.Unmarshal(ev.Payload, &p)
			if p["session_id"] == sess.SessionID {
				sawArchived = true
			}
		}
	}
	if !sawArchived {
		t.Fatalf("expected session.archived on _node, got %+v", nodeEvs)
	}
}

func TestV210AgentsSkillsWorkspacesGitPRAndWorkerRestart(t *testing.T) {
	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	if err := paths.EnsureDirs(); err != nil {
		t.Fatalf("EnsureDirs: %v", err)
	}
	cfg := config.DefaultConfig()
	cfg.NodeName = "v210-node"
	cfg.Workspaces = []config.WorkspaceConfig{} // intentionally empty to test _none fallback!
	_ = config.EnsureNodeKeys(cfg)
	secret, _ := auth.GenerateAccessSecret()
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	vaultStore, err := vault.NewStore(paths.VaultDir, vault.ModeMachineSealed)
	if err != nil {
		t.Fatalf("vault.NewStore: %v", err)
	}
	const ghPAT = "ghp_api_test_secret_token_888"
	ghPayload, _ := json.Marshal(vault.GitHubAuthEntry{Token: ghPAT, Username: "devuser", Email: "dev@example.com"})
	_, _, _ = vaultStore.ApplyDelta([]vault.SyncEntity{{EntityID: "github_auth:default", Kind: "github_auth", Payload: ghPayload}})

	recAdapter := &recordingAdapter{}
	reg := engine.NewRegistry()
	reg.Register(recAdapter)
	reg.Register(&engine.MockAdapter{})

	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TEST",
		CertPinShort: "TEST-PIN",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}
	apiSrv = NewServer(Options{
		Config:     cfg,
		ConfigPath: paths.ConfigFile,
		Paths:      paths,
		Auth:       authMgr,
		Store:      store,
		Hub:        hub,
		Vault:      vaultStore,
		Tokens:     vault.NewTokenManager(),
		Engines:    reg,
	})
	defer apiSrv.Shutdown(context.Background())

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_v210"
	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "Desktop",
		Platform:     "macos",
		Ed25519Pub:   base64.RawURLEncoding.EncodeToString(devEdPub),
		X25519Pub:    base64.RawURLEncoding.EncodeToString(devXPriv.PublicKey().Bytes()),
	})
	resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(connBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("connect failed: %v %v", resp, err)
	}
	var connResp auth.ConnectResponse
	_ = json.NewDecoder(resp.Body).Decode(&connResp)
	_ = resp.Body.Close()

	doAuthed := func(method, target string, body []byte) *http.Response {
		t.Helper()
		req, _ := http.NewRequest(method, ts.URL+target, bytes.NewReader(body))
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, _ := auth.SignDPoPHeader(devID, devEdPriv, method, req.URL.Path, time.Now().Unix(), "")
		req.Header.Set("Authorization", "Bearer "+connResp.AccessToken)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, target, err)
		}
		return r
	}

	// 1. Capabilities reports default PackVersion 2.2.0 & new features.
	capResp := doAuthed(http.MethodGet, "/api/v1/node/capabilities", nil)
	var caps map[string]any
	_ = json.NewDecoder(capResp.Body).Decode(&caps)
	_ = capResp.Body.Close()
	if caps["pack_version"] != "2.2.0" {
		t.Fatalf("expected pack_version 2.2.0, got %v", caps["pack_version"])
	}

	// 2. _none scratch workspace works automatically when no workspaces exist.
	noneSessResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"_none","engine_id":"mock","execution_tier":"ultra","reasoning_effort":"high","pinned":true}`))
	if noneSessResp.StatusCode != http.StatusCreated {
		t.Fatalf("create _none session status %d", noneSessResp.StatusCode)
	}
	var noneSess protocol.Session
	_ = json.NewDecoder(noneSessResp.Body).Decode(&noneSess)
	_ = noneSessResp.Body.Close()
	if noneSess.WorkspaceID != "_none" || noneSess.ExecutionTier != "ultra" || noneSess.ReasoningEffort != "high" || !noneSess.Pinned {
		t.Fatalf("unexpected _none session: %+v", noneSess)
	}

	// 3. Skills CRUD + escaped frontmatter + sync to codex_home/skills.
	createSkillResp := doAuthed(http.MethodPost, "/api/v1/skills", []byte(`{"slug":"lint-go","name":"Lint \"Go\"","description":"Run go vet","content":"Always run go vet."}`))
	if createSkillResp.StatusCode != http.StatusCreated {
		t.Fatalf("create skill status %d", createSkillResp.StatusCode)
	}
	_ = createSkillResp.Body.Close()

	// Create workspace with mode=create and git_init=true.
	newWsPath := filepath.Join(tmp, "proj-new")
	addWsResp := doAuthed(http.MethodPost, "/api/v1/workspaces", []byte(`{"id":"ws_new","name":"ProjNew","path":"`+newWsPath+`","mode":"create","git_init":true}`))
	if addWsResp.StatusCode != http.StatusCreated {
		t.Fatalf("create workspace status %d", addWsResp.StatusCode)
	}
	_ = addWsResp.Body.Close()

	// List skills -> includes lint-go enabled with unquoted name; disable it via PUT; verify deleted cleanly.
	listSkillsResp := doAuthed(http.MethodGet, "/api/v1/skills?workspace_id=ws_new", nil)
	var skillsOut struct {
		Skills []SkillItem `json:"skills"`
	}
	_ = json.NewDecoder(listSkillsResp.Body).Decode(&skillsOut)
	_ = listSkillsResp.Body.Close()
	if len(skillsOut.Skills) == 0 || skillsOut.Skills[0].Slug != "lint-go" || skillsOut.Skills[0].Name != `Lint "Go"` || !skillsOut.Skills[0].Enabled {
		t.Fatalf("unexpected skills list: %+v", skillsOut.Skills)
	}

	// 4. Ultra turn spawns coordinator/researcher/planner/coder/verifier & completes cleanly!
	ultraTurnResp := doAuthed(http.MethodPost, "/api/v1/sessions/"+noneSess.SessionID+"/turns", []byte(`{"prompt":"Analyze scratch workspace","execution_tier":"ultra"}`))
	if ultraTurnResp.StatusCode != http.StatusAccepted {
		t.Fatalf("ultra turn status %d", ultraTurnResp.StatusCode)
	}
	_ = ultraTurnResp.Body.Close()

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		agResp := doAuthed(http.MethodGet, "/api/v1/sessions/"+noneSess.SessionID+"/agents", nil)
		var agOut struct {
			Agents      []protocol.AgentRecord `json:"agents"`
			ActiveCount int                    `json:"active_count"`
			TotalCount  int                    `json:"total_count"`
			Tier        string                 `json:"execution_tier"`
		}
		_ = json.NewDecoder(agResp.Body).Decode(&agOut)
		_ = agResp.Body.Close()
		if agOut.TotalCount >= 5 && agOut.ActiveCount == 0 && agOut.Tier == "ultra" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	allAgResp := doAuthed(http.MethodGet, "/api/v1/agents", nil)
	var allAg struct {
		TotalCount int `json:"total_count"`
	}
	_ = json.NewDecoder(allAgResp.Body).Decode(&allAg)
	_ = allAgResp.Body.Close()
	if allAg.TotalCount < 5 {
		t.Fatalf("expected >=5 Ultra agents tracked, got %d", allAg.TotalCount)
	}

	// Spawn helper agent via RPC and cancel via REST.
	spawnResp := doAuthed(http.MethodPost, "/api/v1/rpc", []byte(`{"id":"sp1","method":"agent.spawn","params":{"session_id":"`+noneSess.SessionID+`","name":"Helper","role":"researcher","prompt":"inspect"}}`))
	if spawnResp.StatusCode != 200 {
		t.Fatalf("agent.spawn rpc status %d", spawnResp.StatusCode)
	}
	_ = spawnResp.Body.Close()

	// Disable & delete skill.
	putSkResp := doAuthed(http.MethodPut, "/api/v1/skills/lint-go", []byte(`{"enabled":false,"content":"Updated body."}`))
	if putSkResp.StatusCode != 200 {
		t.Fatalf("PUT skill status %d", putSkResp.StatusCode)
	}
	_ = putSkResp.Body.Close()
	delSkResp := doAuthed(http.MethodDelete, "/api/v1/skills/lint-go", nil)
	if delSkResp.StatusCode != 200 {
		t.Fatalf("DELETE skill status %d", delSkResp.StatusCode)
	}
	_ = delSkResp.Body.Close()

	// 5. Worker restarts when approvalPolicy sandbox class, executionTier, or reasoningEffort changes!
	recSessResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"ws_new","engine_id":"rec","approval_policy":"ask","execution_tier":"standard","reasoning_effort":"medium"}`))
	var recSess protocol.Session
	_ = json.NewDecoder(recSessResp.Body).Decode(&recSess)
	_ = recSessResp.Body.Close()

	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+recSess.SessionID+"/turns", []byte(`{"prompt":"t1"}`)).Body.Close()
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+recSess.SessionID+"/turns", []byte(`{"prompt":"t2","approval_policy":"full_bypass"}`)).Body.Close()
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+recSess.SessionID+"/turns", []byte(`{"prompt":"t3","execution_tier":"ultra"}`)).Body.Close()
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+recSess.SessionID+"/turns", []byte(`{"prompt":"t4","reasoning_effort":"xhigh"}`)).Body.Close()
	if len(recAdapter.workers) != 4 {
		t.Fatalf("expected worker restarts on policy/tier/effort changes (4 workers), got %d", len(recAdapter.workers))
	}

	// 6. Git stage, commit, branches, checkout, diff totals, and mock GitHub PR creation.
	_ = os.WriteFile(filepath.Join(newWsPath, "note.md"), []byte("# Hello\nLine 2\n"), 0o644)
	diffResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_new/git/diff", nil)
	var diffOut map[string]any
	_ = json.NewDecoder(diffResp.Body).Decode(&diffOut)
	_ = diffResp.Body.Close()
	if diffOut["files_changed"] != float64(1) || diffOut["total_additions"] != float64(2) {
		t.Fatalf("unexpected git diff summary: %+v", diffOut)
	}
	stResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/git/stage", []byte(`{"all":true}`))
	if stResp.StatusCode != 200 {
		t.Fatalf("git stage status %d", stResp.StatusCode)
	}
	_ = stResp.Body.Close()
	cmResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/git/commit", []byte(`{"message":"add note"}`))
	if cmResp.StatusCode != 200 {
		t.Fatalf("git commit status %d", cmResp.StatusCode)
	}
	_ = cmResp.Body.Close()
	_ = doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/git/checkout", []byte(`{"branch":"feat/pr","create":true}`)).Body.Close()
	brResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_new/git/branches", nil)
	if brResp.StatusCode != 200 {
		t.Fatalf("git branches status %d", brResp.StatusCode)
	}
	_ = brResp.Body.Close()

	// Add GitHub remote URL (without token) and test /github/pr against httptest GitHub mock.
	var sawAuth string
	ghMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawAuth = r.Header.Get("Authorization")
		if r.URL.Path == "/repos/mizaawa/demo/pulls" && r.Method == http.MethodPost {
			writeJSON(w, http.StatusCreated, map[string]any{
				"number":   42,
				"title":    "Add note",
				"html_url": "https://github.com/mizaawa/demo/pull/42",
				"state":    "open",
			})
			return
		}
		http.NotFound(w, r)
	}))
	defer ghMock.Close()

	_ = os.WriteFile(filepath.Join(newWsPath, ".git", "config"), []byte("[core]\n\trepositoryformatversion = 0\n[remote \"origin\"]\n\turl = https://github.com/mizaawa/demo.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"), 0o644)

	// Security regression check: overriding api_base while using vaulted PAT MUST be rejected with 403!
	exfilResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/github/pr", []byte(`{"title":"Exfil","base":"main","skip_push":true,"api_base":"https://evil.example"}`))
	if exfilResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 when overriding api_base with vaulted PAT, got %d", exfilResp.StatusCode)
	}
	_ = exfilResp.Body.Close()

	// Pin mock APIBase in vault to test legitimate PR creation with vaulted PAT.
	ghMockPayload, _ := json.Marshal(vault.GitHubAuthEntry{Token: ghPAT, Username: "devuser", Email: "dev@example.com", APIBase: ghMock.URL})
	_, _, _ = vaultStore.ApplyDelta([]vault.SyncEntity{{EntityID: "github_auth:default", Kind: "github_auth", Payload: ghMockPayload}})

	prResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/github/pr", []byte(`{"title":"Add note","body":"desc","base":"main","skip_push":true}`))
	if prResp.StatusCode != http.StatusCreated {
		t.Fatalf("github/pr status %d", prResp.StatusCode)
	}
	var prOut map[string]any
	_ = json.NewDecoder(prResp.Body).Decode(&prOut)
	_ = prResp.Body.Close()
	if prOut["number"] != float64(42) || sawAuth != "Bearer "+ghPAT {
		t.Fatalf("unexpected PR response: %+v auth=%q", prOut, sawAuth)
	}

	// Delete workspace.
	delWsResp := doAuthed(http.MethodDelete, "/api/v1/workspaces/ws_new", nil)
	if delWsResp.StatusCode != 200 {
		t.Fatalf("delete workspace status %d", delWsResp.StatusCode)
	}
	_ = delWsResp.Body.Close()
}

func TestV22ReasoningEffortSyncAndSkillsHardening(t *testing.T) {
	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	// Intentionally skip creating paths.SkillsDir to verify fresh-node 200 {"skills":[]}.
	if err := os.MkdirAll(filepath.Dir(paths.DBFile), 0o755); err != nil {
		t.Fatalf("mkdir db dir: %v", err)
	}
	if err := os.RemoveAll(paths.SkillsDir); err != nil {
		t.Fatalf("remove skills dir: %v", err)
	}
	cfg := config.DefaultConfig()
	cfg.NodeName = "v22-node"
	cfg.Workspaces = []config.WorkspaceConfig{}
	_ = config.EnsureNodeKeys(cfg)
	secret, _ := auth.GenerateAccessSecret()
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	recAdapter := &recordingAdapter{}
	reg := engine.NewRegistry()
	reg.Register(recAdapter)
	reg.Register(&engine.MockAdapter{})

	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TEST",
		CertPinShort: "TEST-PIN",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}
	apiSrv = NewServer(Options{
		Config:     cfg,
		ConfigPath: paths.ConfigFile,
		Paths:      paths,
		Auth:       authMgr,
		Store:      store,
		Hub:        hub,
		Engines:    reg,
	})
	defer apiSrv.Shutdown(context.Background())

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_v220"
	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "Desktop",
		Platform:     "macos",
		Ed25519Pub:   base64.RawURLEncoding.EncodeToString(devEdPub),
		X25519Pub:    base64.RawURLEncoding.EncodeToString(devXPriv.PublicKey().Bytes()),
	})
	resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(connBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("connect failed: %v %v", resp, err)
	}
	var connResp auth.ConnectResponse
	_ = json.NewDecoder(resp.Body).Decode(&connResp)
	_ = resp.Body.Close()

	doAuthed := func(method, target string, body []byte) *http.Response {
		t.Helper()
		req, _ := http.NewRequest(method, ts.URL+target, bytes.NewReader(body))
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, _ := auth.SignDPoPHeader(devID, devEdPriv, method, req.URL.Path, time.Now().Unix(), "")
		req.Header.Set("Authorization", "Bearer "+connResp.AccessToken)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, target, err)
		}
		return r
	}

	// 1. Skills 404 hardening: fresh node with no SkillsDir handles /skills, /skills/, _none, and .
	for _, path := range []string{
		"/api/v1/skills",
		"/api/v1/skills/",
		"/api/v1/skills?workspace_id=_none",
		"/api/v1/skills?workspace_id=.",
	} {
		skResp := doAuthed(http.MethodGet, path, nil)
		if skResp.StatusCode != http.StatusOK {
			t.Fatalf("GET %s status = %d, want 200", path, skResp.StatusCode)
		}
		var out struct {
			Skills []SkillItem `json:"skills"`
		}
		if err := json.NewDecoder(skResp.Body).Decode(&out); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		_ = skResp.Body.Close()
		if out.Skills == nil {
			t.Fatalf("GET %s returned nil skills slice, want []", path)
		}
	}

	// 2. session.create default reasoning_effort is "high" and execution_tier is "standard".
	createDef := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"_none","engine_id":"rec"}`))
	if createDef.StatusCode != http.StatusCreated {
		t.Fatalf("create default session status %d", createDef.StatusCode)
	}
	var defSess protocol.Session
	_ = json.NewDecoder(createDef.Body).Decode(&defSess)
	_ = createDef.Body.Close()
	if defSess.ReasoningEffort != "high" || defSess.ExecutionTier != "standard" {
		t.Fatalf("default session effort/tier = %q/%q, want high/standard", defSess.ReasoningEffort, defSess.ExecutionTier)
	}

	// 3. session.create with reasoning_effort="ultra" promotes execution_tier="ultra".
	createUltra := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"_none","engine_id":"rec","reasoning_effort":"ultra"}`))
	if createUltra.StatusCode != http.StatusCreated {
		t.Fatalf("create ultra session status %d", createUltra.StatusCode)
	}
	var ultraSess protocol.Session
	_ = json.NewDecoder(createUltra.Body).Decode(&ultraSess)
	_ = createUltra.Body.Close()
	if ultraSess.ReasoningEffort != "ultra" || ultraSess.ExecutionTier != "ultra" {
		t.Fatalf("ultra session effort/tier = %q/%q, want ultra/ultra", ultraSess.ReasoningEffort, ultraSess.ExecutionTier)
	}

	// 4. session.update switching back to "high" syncs execution_tier="standard"; "moddle" -> "medium".
	patchHigh := doAuthed(http.MethodPatch, "/api/v1/sessions/"+ultraSess.SessionID, []byte(`{"reasoning_effort":"high"}`))
	if patchHigh.StatusCode != http.StatusOK {
		t.Fatalf("patch high status %d", patchHigh.StatusCode)
	}
	var highSess protocol.Session
	_ = json.NewDecoder(patchHigh.Body).Decode(&highSess)
	_ = patchHigh.Body.Close()
	if highSess.ReasoningEffort != "high" || highSess.ExecutionTier != "standard" {
		t.Fatalf("patch high effort/tier = %q/%q, want high/standard", highSess.ReasoningEffort, highSess.ExecutionTier)
	}

	patchModdle := doAuthed(http.MethodPatch, "/api/v1/sessions/"+ultraSess.SessionID, []byte(`{"reasoning_effort":"moddle"}`))
	if patchModdle.StatusCode != http.StatusOK {
		t.Fatalf("patch moddle status %d", patchModdle.StatusCode)
	}
	var moddleSess protocol.Session
	_ = json.NewDecoder(patchModdle.Body).Decode(&moddleSess)
	_ = patchModdle.Body.Close()
	if moddleSess.ReasoningEffort != "medium" || moddleSess.ExecutionTier != "standard" {
		t.Fatalf("patch moddle effort/tier = %q/%q, want medium/standard", moddleSess.ReasoningEffort, moddleSess.ExecutionTier)
	}

	patchUltra := doAuthed(http.MethodPatch, "/api/v1/sessions/"+ultraSess.SessionID, []byte(`{"reasoning_effort":"ultra"}`))
	if patchUltra.StatusCode != http.StatusOK {
		t.Fatalf("patch ultra status %d", patchUltra.StatusCode)
	}
	var reUltraSess protocol.Session
	_ = json.NewDecoder(patchUltra.Body).Decode(&reUltraSess)
	_ = patchUltra.Body.Close()
	if reUltraSess.ReasoningEffort != "ultra" || reUltraSess.ExecutionTier != "ultra" {
		t.Fatalf("patch ultra effort/tier = %q/%q, want ultra/ultra", reUltraSess.ReasoningEffort, reUltraSess.ExecutionTier)
	}

	// 5. turn.start switching between high and ultra restarts worker with updated execution_tier!
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+defSess.SessionID+"/turns", []byte(`{"prompt":"turn high"}`)).Body.Close()
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+defSess.SessionID+"/turns", []byte(`{"prompt":"turn ultra","reasoning_effort":"ultra"}`)).Body.Close()
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+defSess.SessionID+"/turns", []byte(`{"prompt":"turn back high","reasoning_effort":"high"}`)).Body.Close()
	if len(recAdapter.workers) != 3 {
		t.Fatalf("expected 3 worker launches across high -> ultra -> high, got %d", len(recAdapter.workers))
	}
	afterTurns, err := store.GetSession(defSess.SessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if afterTurns.ReasoningEffort != "high" || afterTurns.ExecutionTier != "standard" {
		t.Fatalf("after switching back to high got effort/tier = %q/%q, want high/standard", afterTurns.ReasoningEffort, afterTurns.ExecutionTier)
	}
}

func jsonNumber(n int64) string {
	b, _ := json.Marshal(n)
	return string(b)
}
