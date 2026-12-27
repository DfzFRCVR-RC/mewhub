package vault

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestEnvelopeSealOpenAndTamper(t *testing.T) {
	nodePriv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen node x25519: %v", err)
	}
	devPub, devPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen dev ed25519: %v", err)
	}

	plaintext := []byte(`{"keys":["sk-live-super-secret-9999"],"note":"hello mewhub"}`)
	aad := "node-1:sync:v1"
	env, err := SealEnvelope(plaintext, aad, "dev-ios-1", nodePriv.PublicKey(), devPriv)
	if err != nil {
		t.Fatalf("SealEnvelope: %v", err)
	}
	if env.V != 1 || env.DeviceID != "dev-ios-1" || env.AAD != aad {
		t.Fatalf("unexpected envelope metadata: %+v", env)
	}

	got, err := OpenEnvelope(env, nodePriv, devPub)
	if err != nil {
		t.Fatalf("OpenEnvelope: %v", err)
	}
	if !bytes.Equal(got, plaintext) {
		t.Fatalf("plaintext mismatch: got %q, want %q", got, plaintext)
	}

	// Verify standard-padded base64 inputs also open cleanly (cross-platform tolerance).
	reEncodeStd := func(rawURL string) string {
		b, err := decodeBase64Flex(rawURL)
		if err != nil {
			t.Fatalf("decode: %v", err)
		}
		return base64.StdEncoding.EncodeToString(b)
	}
	stdEnv := env
	stdEnv.EphemeralPub = reEncodeStd(env.EphemeralPub)
	stdEnv.Nonce = reEncodeStd(env.Nonce)
	stdEnv.Ciphertext = reEncodeStd(env.Ciphertext)
	// Re-sign over the std-encoded UTF-8 fields.
	digest := envelopeSignDigest(stdEnv)
	stdEnv.Sig = base64.StdEncoding.EncodeToString(ed25519.Sign(devPriv, digest[:]))
	gotStd, err := OpenEnvelope(stdEnv, nodePriv, devPub)
	if err != nil || !bytes.Equal(gotStd, plaintext) {
		t.Fatalf("OpenEnvelope with StdEncoding failed: err=%v got=%q", err, gotStd)
	}

	// Tampered AAD must fail signature check.
	tampered := env
	tampered.AAD = "node-1:sync:v2"
	if _, err := OpenEnvelope(tampered, nodePriv, devPub); err == nil {
		t.Fatal("expected error for tampered AAD")
	}

	// Wrong device public key must fail.
	otherPub, _, _ := ed25519.GenerateKey(rand.Reader)
	if _, err := OpenEnvelope(env, nodePriv, otherPub); err == nil {
		t.Fatal("expected error for wrong device Ed25519 key")
	}

	// Wrong node private key must fail decryption.
	otherNode, _ := ecdh.X25519().GenerateKey(rand.Reader)
	if _, err := OpenEnvelope(env, otherNode, devPub); err == nil {
		t.Fatal("expected error for wrong node X25519 key")
	}
}

func TestStoreMachineSealedPersistenceConflictsAndWipe(t *testing.T) {
	dir := t.TempDir()
	store, err := NewStore(dir, ModeMachineSealed)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}

	rawKey := "sk-prod-very-secret-key-88421"
	p1 := ProviderEntry{
		ID:              "openai-main",
		Kind:            "openai",
		Name:            "OpenAI Main",
		BaseURL:         "https://api.openai.com/v1",
		UseResponsesAPI: true,
		Keys:            []string{rawKey},
		SecretHeaders:   map[string]string{"X-Custom-Auth": "Bearer tok-secret-header-777"},
		Models:          []ModelEntry{{ID: "gpt-5", DisplayName: "GPT-5", ContextLength: 200000}},
	}
	m1 := MCPEntry{
		ID:            "github-mcp",
		Name:          "GitHub",
		URL:           "https://mcp.example.com/github",
		Transport:     "streamableHttp",
		Enabled:       true,
		DisabledTools: []string{"delete_repo"},
		Headers:       map[string]string{"Authorization": "Bearer ghp_supersecrettoken12345"},
	}
	s1 := SearchEntry{ID: "tavily", Type: "tavily", APIKey: "tvly-secret-search-5555", MaxResults: 5}
	sk1 := SkillEntry{ID: "skill-1", Slug: "code-review", Title: "Review", Content: "Be strict."}

	mustJSON := func(v any) json.RawMessage {
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatalf("marshal: %v", err)
		}
		return b
	}

	rev, err := store.ApplySnapshot([]SyncEntity{
		{EntityID: "provider:openai-main", Kind: "provider", HLC: "2026-12-26T01:00:00Z#1", WriterDevice: "dev-a", Payload: mustJSON(p1)},
		{EntityID: "mcp:github-mcp", Kind: "mcp", HLC: "2026-12-26T01:00:00Z#2", WriterDevice: "dev-a", Payload: mustJSON(m1)},
		{EntityID: "search:tavily", Kind: "search", HLC: "2026-12-26T01:00:00Z#3", WriterDevice: "dev-a", Payload: mustJSON(s1)},
		{EntityID: "skill:skill-1", Kind: "skill", HLC: "2026-12-26T01:00:00Z#4", WriterDevice: "dev-a", Payload: mustJSON(sk1)},
	})
	if err != nil {
		t.Fatalf("ApplySnapshot: %v", err)
	}
	if rev != 1 {
		t.Fatalf("expected revision 1, got %d", rev)
	}

	// Verify encrypted file on disk does NOT contain plaintext secret and has 0600 perms.
	encBytes, err := os.ReadFile(filepath.Join(dir, vaultFileName))
	if err != nil {
		t.Fatalf("read encrypted vault: %v", err)
	}
	if bytes.Contains(encBytes, []byte(rawKey)) {
		t.Fatal("plaintext secret leaked into secrets.vault.enc")
	}
	vmkInfo, err := os.Stat(filepath.Join(dir, vmkFileName))
	if err != nil {
		t.Fatalf("stat vmk: %v", err)
	}
	if vmkInfo.Mode().Perm() != 0o600 {
		t.Fatalf("expected VMK mode 0600, got %o", vmkInfo.Mode().Perm())
	}

	// Re-open store from disk and verify reload.
	reloaded, err := NewStore(dir, ModeMachineSealed)
	if err != nil {
		t.Fatalf("reopen store: %v", err)
	}
	sum := reloaded.Summary()
	if sum.ProviderCount != 1 || sum.MCPCount != 1 || sum.SearchCount != 1 || sum.SkillCount != 1 {
		t.Fatalf("unexpected reloaded summary: %+v", sum)
	}
	gotP, ok := reloaded.GetProvider("openai-main")
	if !ok || len(gotP.Keys) != 1 || gotP.Keys[0] != rawKey {
		t.Fatalf("unexpected reloaded provider: %+v ok=%v", gotP, ok)
	}

	// AllActiveSecrets must collect all secrets + stripped Bearer values.
	secrets := reloaded.AllActiveSecrets()
	joined := strings.Join(secrets, "\n")
	for _, mustContain := range []string{rawKey, "tok-secret-header-777", "ghp_supersecrettoken12345", "tvly-secret-search-5555"} {
		if !strings.Contains(joined, mustContain) {
			t.Fatalf("AllActiveSecrets missing %q; got %v", mustContain, secrets)
		}
	}

	// Multi-device conflict detection on stale BaseHash from dev-b.
	p1Conflict := p1
	p1Conflict.Keys = []string{"sk-prod-conflict-key-99999"}
	_, conflicts, err := reloaded.ApplyDelta([]SyncEntity{
		{
			EntityID:     "provider:openai-main",
			Kind:         "provider",
			HLC:          "2026-12-26T02:00:00Z#1",
			BaseHash:     "stale-base-hash",
			WriterDevice: "dev-b",
			Payload:      mustJSON(p1Conflict),
		},
	})
	if err != nil {
		t.Fatalf("ApplyDelta conflict: %v", err)
	}
	if len(conflicts) != 1 {
		t.Fatalf("expected 1 conflict, got %d", len(conflicts))
	}
	if strings.Contains(conflicts[0].ExistingMask, rawKey) || strings.Contains(conflicts[0].IncomingMask, "sk-prod-conflict-key-99999") {
		t.Fatalf("conflict mask leaked raw secret: %+v", conflicts[0])
	}
	if err := reloaded.ResolveConflict("provider:openai-main", "keep_incoming"); err != nil {
		t.Fatalf("ResolveConflict: %v", err)
	}
	gotP2, _ := reloaded.GetProvider("openai-main")
	if gotP2.Keys[0] != "sk-prod-conflict-key-99999" {
		t.Fatalf("expected incoming key after resolution, got %v", gotP2.Keys)
	}

	// Revoke one entity.
	if err := reloaded.RevokeEntities([]string{"mcp:github-mcp"}); err != nil {
		t.Fatalf("RevokeEntities: %v", err)
	}
	if _, ok := reloaded.GetMCP("github-mcp"); ok {
		t.Fatal("expected github-mcp to be revoked")
	}

	// Signed wipe clears memory and removes disk files.
	nodePub, nodePriv, _ := ed25519.GenerateKey(rand.Reader)
	receipt, err := reloaded.Wipe(nodePriv)
	if err != nil {
		t.Fatalf("Wipe: %v", err)
	}
	if receipt.EntitiesCleared != 3 || receipt.Sig == "" {
		t.Fatalf("unexpected wipe receipt: %+v", receipt)
	}
	sigBytes, err := decodeBase64Flex(receipt.Sig)
	if err != nil {
		t.Fatalf("decode wipe sig: %v", err)
	}
	msg := "mewhub-wipe-v1:" + string(mustFormatWipeMsg(receipt))
	if !ed25519.Verify(nodePub, []byte(msg), sigBytes) {
		t.Fatal("wipe receipt signature verification failed")
	}
	if _, err := os.Stat(filepath.Join(dir, vaultFileName)); !os.IsNotExist(err) {
		t.Fatal("expected secrets.vault.enc to be removed after wipe")
	}
}

func mustFormatWipeMsg(r WipeReceipt) []byte {
	b, _ := json.Marshal(r.WipedAt)
	c, _ := json.Marshal(r.EntitiesCleared)
	return []byte(string(b) + ":" + string(c) + ":" + r.Mode)
}

func TestStoreRAMOnlyZeroDisk(t *testing.T) {
	dir := t.TempDir()
	store, err := NewStore(dir, ModeRAMOnly)
	if err != nil {
		t.Fatalf("NewStore ram_only: %v", err)
	}
	payload, _ := json.Marshal(ProviderEntry{ID: "p1", Kind: "openai", Name: "P1", BaseURL: "https://example.com", Keys: []string{"sk-ram-only-123456"}})
	if _, err := store.ApplySnapshot([]SyncEntity{{EntityID: "p1", Kind: "provider", Payload: payload}}); err != nil {
		t.Fatalf("ApplySnapshot ram_only: %v", err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("readdir: %v", err)
	}
	if len(entries) != 0 {
		t.Fatalf("ram_only mode wrote files to disk: %v", entries)
	}
}

func TestTokenManagerBudgetAndRevocation(t *testing.T) {
	tm := NewTokenManager()
	tok, err := tm.Mint(TokenScope{
		SessionID:        "sess-1",
		WorkspaceID:      "ws-1",
		AllowedProviders: []string{"openai-main"},
		Budget: BudgetPolicy{
			MaxTurnTokens: 1000,
			MaxTurnUSD:    0.50,
			MaxDailyUSD:   1.00,
		},
		ExpiresAt: time.Now().Add(time.Minute),
	})
	if err != nil {
		t.Fatalf("Mint: %v", err)
	}
	if !strings.HasPrefix(tok, "mht_v1.sess-1.") {
		t.Fatalf("unexpected token format: %q", tok)
	}
	scope, ok := tm.Validate(tok)
	if !ok || scope.SessionID != "sess-1" {
		t.Fatalf("Validate failed: ok=%v scope=%+v", ok, scope)
	}

	if err := tm.RecordUsage("sess-1", 400, 100, 200, 0.30); err != nil {
		t.Fatalf("expected within budget, got %v", err)
	}
	if err := tm.RecordUsage("sess-1", 100, 0, 100, 0.30); !errors.Is(err, ErrBudgetExceeded) {
		t.Fatalf("expected ErrBudgetExceeded on turn USD, got %v", err)
	}

	// TopUpTurnUSD raises turn budget so CheckBudget passes again.
	tm.TopUpTurnUSD("sess-1", 0.50)
	if err := tm.CheckBudget("sess-1"); err != nil {
		t.Fatalf("expected CheckBudget to pass after TopUpTurnUSD, got %v", err)
	}
	snap := tm.UsageOf("sess-1")
	if snap.TotalTokens != 800 || snap.ExtraTurnUSD != 0.50 {
		t.Fatalf("unexpected usage snapshot: %+v", snap)
	}

	tm.RevokeSession("sess-1")
	if _, ok := tm.Validate(tok); ok {
		t.Fatal("expected revoked token to fail validation")
	}
}

func TestScrubberVariantsAndCrossChunkSplitting(t *testing.T) {
	secret := "sk-live/abc+123&xyz=987654"
	sc := NewScrubber([]string{secret})

	b64 := base64.StdEncoding.EncodeToString([]byte(secret))
	urlEsc := url.QueryEscape(secret)
	jsonEsc := strings.ReplaceAll(secret, "/", `\/`)

	payload := "raw=" + secret + " b64=" + b64 + " url=" + urlEsc + " json=" + jsonEsc + " end"

	// Test stateless ScrubBytes.
	cleaned := string(sc.ScrubBytes([]byte(payload)))
	for _, needle := range []string{secret, b64, urlEsc, jsonEsc} {
		if strings.Contains(cleaned, needle) {
			t.Fatalf("ScrubBytes leaked variant %q in %q", needle, cleaned)
		}
	}

	// Test streaming 1-byte-at-a-time chunking (worst-case split boundary).
	var out bytes.Buffer
	for i := 0; i < len(payload); i++ {
		if part := sc.ScrubChunk([]byte{payload[i]}); len(part) > 0 {
			out.Write(part)
		}
	}
	if tail := sc.Flush(); len(tail) > 0 {
		out.Write(tail)
	}
	streamed := out.String()
	for _, needle := range []string{secret, b64, urlEsc, jsonEsc} {
		if strings.Contains(streamed, needle) {
			t.Fatalf("streaming ScrubChunk leaked variant %q in %q", needle, streamed)
		}
	}
	if !strings.HasPrefix(streamed, "raw=[REDACTED]") || !strings.HasSuffix(streamed, " end") {
		t.Fatalf("unexpected streamed output: %q", streamed)
	}
}

func TestGitHubAuthVaultLifecycleAndScrubbing(t *testing.T) {
	dir := t.TempDir()
	st, err := NewStore(dir, ModeMachineSealed)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	const pat = "ghp_TESTTOKEN1234567890SECRET"
	ghJSON, _ := json.Marshal(GitHubAuthEntry{
		Token:    pat,
		Username: "octocat",
		Email:    "octo@example.com",
		APIBase:  "https://api.github.com",
	})
	if _, _, err := st.ApplyDelta([]SyncEntity{{
		EntityID:     "github_auth:default",
		Kind:         "github_auth",
		HLC:          "2026-12-27T01:00:00Z#1",
		WriterDevice: "dev-a",
		Payload:      ghJSON,
	}}); err != nil {
		t.Fatalf("ApplyDelta github_auth: %v", err)
	}
	if !st.Summary().HasGitHubAuth {
		t.Fatalf("expected HasGitHubAuth=true in summary: %+v", st.Summary())
	}

	// Ensure secret is NOT plaintext on disk and IS reloaded from sealed vault.
	encBytes, _ := os.ReadFile(filepath.Join(dir, vaultFileName))
	if bytes.Contains(encBytes, []byte(pat)) {
		t.Fatalf("GitHub PAT leaked in plaintext inside secrets.vault.enc")
	}
	reloaded, err := NewStore(dir, ModeMachineSealed)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	gh, ok := reloaded.GetGitHubAuth()
	if !ok || gh.Token != pat || gh.Username != "octocat" {
		t.Fatalf("unexpected reloaded github auth: %+v ok=%v", gh, ok)
	}
	if !strings.Contains(strings.Join(reloaded.AllActiveSecrets(), ","), pat) {
		t.Fatalf("AllActiveSecrets missing GitHub PAT")
	}

	// Conflict masking must never expose raw PAT.
	ghConflict, _ := json.Marshal(GitHubAuthEntry{Token: "ghp_OTHERSECRET999999999", Username: "other"})
	_, conflicts, err := reloaded.ApplyDelta([]SyncEntity{{
		EntityID:     "github_auth:default",
		Kind:         "github_auth",
		BaseHash:     "stale-hash",
		WriterDevice: "dev-b",
		Payload:      ghConflict,
	}})
	if err != nil || len(conflicts) != 1 {
		t.Fatalf("expected conflict on github_auth: err=%v conflicts=%+v", err, conflicts)
	}
	if strings.Contains(conflicts[0].ExistingMask, pat) || strings.Contains(conflicts[0].IncomingMask, "ghp_OTHERSECRET999999999") {
		t.Fatalf("conflict mask leaked GitHub PAT: %+v", conflicts[0])
	}

	// Revoke removes github_auth.
	if err := reloaded.RevokeEntities([]string{"github_auth:default"}); err != nil {
		t.Fatalf("RevokeEntities: %v", err)
	}
	if reloaded.Summary().HasGitHubAuth {
		t.Fatalf("expected HasGitHubAuth=false after revoke")
	}
	if _, ok := reloaded.GetGitHubAuth(); ok {
		t.Fatalf("expected GetGitHubAuth false after revoke")
	}

	// Wipe clears github_auth and counts it.
	_, _, _ = reloaded.ApplyDelta([]SyncEntity{{EntityID: "github_auth:default", Kind: "github_auth", Payload: ghJSON}})
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	rec, err := reloaded.Wipe(priv)
	if err != nil || rec.EntitiesCleared != 1 || reloaded.Summary().HasGitHubAuth {
		t.Fatalf("unexpected wipe result: rec=%+v err=%v sum=%+v", rec, err, reloaded.Summary())
	}
}

func TestKeyFingerprintVectorAndHelpers(t *testing.T) {
	if fp := KeyFingerprint(""); fp != "" {
		t.Fatalf("expected empty fingerprint for empty key, got %q", fp)
	}
	if fp := KeyFingerprint("   \t\n  "); fp != "" {
		t.Fatalf("expected empty fingerprint for whitespace key, got %q", fp)
	}
	sum := sha256.Sum256([]byte("mewhub-key-fp-v1:sk-test"))
	want := hex.EncodeToString(sum[:])[:16]
	if got := KeyFingerprint("  sk-test  "); got != want {
		t.Fatalf("KeyFingerprint mismatch: got %q, want %q", got, want)
	}
	if got := normalizeBaseURL(" HTTPS://API.OpenAI.COM:443/v1/// "); got != "https://api.openai.com/v1" {
		t.Fatalf("normalizeBaseURL https default port got %q", got)
	}
	if got := normalizeBaseURL("http://localhost:80/v1/"); got != "http://localhost/v1" {
		t.Fatalf("normalizeBaseURL http default port got %q", got)
	}
	if got := normalizeBaseURL("https://example.com:8443/v1/"); got != "https://example.com:8443/v1" {
		t.Fatalf("normalizeBaseURL custom port got %q", got)
	}
}

func TestMultiDeviceMergeDedupSameIDDifferentUUIDsAndSeparateProviders(t *testing.T) {
	mustJSON := func(v any) json.RawMessage {
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatalf("marshal: %v", err)
		}
		return b
	}

	const (
		keyA = "sk-key-alpha-111111"
		keyB = "sk-key-bravo-222222"
		keyC = "sk-key-charlie-333333"
		keyD = "sk-key-delta-444444"
		keyE = "sk-key-echo-555555"
	)

	// 1. Same provider ID: Phone A [A,B,C] + Phone B [C,D,E] -> [A,B,C,D,E].
	s1, err := NewStore("", ModeRAMOnly)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	pA := ProviderEntry{ID: "openai-main", Kind: "openai", Name: "OpenAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyA, keyB, keyC, " " + keyA + " "}}
	_, repA, err := s1.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:openai-main", Kind: "provider", HLC: "2026-12-27T01:00:00Z#1", Payload: mustJSON(pA)},
	}, "phone-a")
	if err != nil {
		t.Fatalf("ApplySnapshotWithReport phone-a: %v", err)
	}
	if repA.ProvidersAdded != 1 || repA.KeysAdded != 3 || repA.KeysDeduplicated != 1 || repA.KeysTotal != 3 {
		t.Fatalf("unexpected repA (with intra-payload dup): %+v", repA)
	}

	pB := ProviderEntry{ID: "openai-main", Kind: "openai", Name: "OpenAI", BaseURL: "https://api.openai.com/v1/", Keys: []string{keyC, keyD, keyE}}
	_, repB, err := s1.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:openai-main", Kind: "provider", HLC: "2026-12-27T01:05:00Z#1", Payload: mustJSON(pB)},
	}, "phone-b")
	if err != nil {
		t.Fatalf("ApplySnapshotWithReport phone-b: %v", err)
	}
	if repB.ProvidersMerged != 1 || repB.ProvidersAdded != 0 || repB.KeysAdded != 2 || repB.KeysDeduplicated != 1 || repB.KeysTotal != 5 {
		t.Fatalf("unexpected repB: %+v", repB)
	}
	gotMerged, ok := s1.GetProvider("openai-main")
	if !ok || !slices.Equal(gotMerged.Keys, []string{keyA, keyB, keyC, keyD, keyE}) {
		t.Fatalf("unexpected merged keys: ok=%v keys=%v", ok, gotMerged.Keys)
	}

	// Idempotent re-push of Phone B reports ProvidersUnchanged=1, KeysAdded=0, KeysDeduplicated=3.
	_, repB2, err := s1.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:openai-main", Kind: "provider", HLC: "2026-12-27T01:06:00Z#1", Payload: mustJSON(pB)},
	}, "phone-b")
	if err != nil {
		t.Fatalf("re-push phone-b: %v", err)
	}
	if repB2.ProvidersUnchanged != 1 || repB2.KeysAdded != 0 || repB2.KeysDeduplicated != 3 || repB2.KeysTotal != 5 {
		t.Fatalf("unexpected idempotent repB2: %+v", repB2)
	}

	// 2. Different local UUIDs same kind+base_url -> 1 canonical provider + alias + model AliasLocalIDs.
	s2, _ := NewStore("", ModeRAMOnly)
	_, _, err = s2.ApplySnapshotWithReport([]SyncEntity{
		{
			EntityID: "provider:uuid-a",
			Kind:     "provider",
			HLC:      "2026-12-27T01:00:00Z#1",
			Payload: mustJSON(ProviderEntry{
				ID: "uuid-a", Kind: "openai", Name: "Work OpenAI", BaseURL: "https://api.openai.com:443/v1/",
				Keys:    []string{keyA, keyB, keyC},
				Headers: map[string]string{"X-From-A": "1"},
				Models:  []ModelEntry{{ID: "gpt-5", LocalID: "loc-a"}},
			}),
		},
	}, "phone-a")
	if err != nil {
		t.Fatalf("s2 phone-a: %v", err)
	}
	_, repDiffUUID, err := s2.ApplySnapshotWithReport([]SyncEntity{
		{
			EntityID: "provider:uuid-b",
			Kind:     "provider",
			HLC:      "2026-12-27T01:05:00Z#1",
			Payload: mustJSON(ProviderEntry{
				ID: "uuid-b", Kind: "openai", Name: "My OpenAI", BaseURL: "https://API.OPENAI.COM/v1",
				Keys:    []string{keyC, keyD, keyE},
				Headers: map[string]string{"X-From-B": "2"},
				Models:  []ModelEntry{{ID: "gpt-5", LocalID: "loc-b"}},
			}),
		},
	}, "phone-b")
	if err != nil {
		t.Fatalf("s2 phone-b: %v", err)
	}
	if repDiffUUID.ProvidersMerged != 1 || repDiffUUID.KeysAdded != 2 || repDiffUUID.KeysDeduplicated != 1 || repDiffUUID.KeysTotal != 5 {
		t.Fatalf("unexpected diff-UUID merge report: %+v", repDiffUUID)
	}
	if s2.ResolveProviderID("uuid-b") != "uuid-a" {
		t.Fatalf("expected alias uuid-b -> uuid-a, got %q", s2.ResolveProviderID("uuid-b"))
	}
	viaAlias, ok := s2.GetProvider("uuid-b")
	if !ok || viaAlias.ID != "uuid-a" || len(viaAlias.Keys) != 5 {
		t.Fatalf("GetProvider(alias) failed: ok=%v p=%+v", ok, viaAlias)
	}
	if viaAlias.Headers["X-From-A"] != "1" || viaAlias.Headers["X-From-B"] != "2" {
		t.Fatalf("expected merged headers, got %+v", viaAlias.Headers)
	}
	if len(viaAlias.Models) != 1 || !slices.Contains(viaAlias.Models[0].AliasLocalIDs, "loc-b") {
		t.Fatalf("expected AliasLocalIDs to contain loc-b, got %+v", viaAlias.Models)
	}

	// 3. Phone A 3 separate providers [A,B,C] + Phone B 3 separate providers [C'(diff UUID), D, E] -> 5 unique providers.
	s3, _ := NewStore("", ModeRAMOnly)
	_, _, err = s3.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:pa", Kind: "provider", HLC: "t1", Payload: mustJSON(ProviderEntry{ID: "pa", Kind: "openai", Name: "PA", BaseURL: "https://a.example/v1", Keys: []string{keyA}})},
		{EntityID: "provider:pb", Kind: "provider", HLC: "t2", Payload: mustJSON(ProviderEntry{ID: "pb", Kind: "openai", Name: "PB", BaseURL: "https://b.example/v1", Keys: []string{keyB}})},
		{EntityID: "provider:pc", Kind: "provider", HLC: "t3", Payload: mustJSON(ProviderEntry{ID: "pc", Kind: "openai", Name: "PC", BaseURL: "https://c.example/v1", Keys: []string{keyC}})},
	}, "phone-a")
	if err != nil {
		t.Fatalf("s3 phone-a: %v", err)
	}
	_, repSep, err := s3.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:pc2", Kind: "provider", HLC: "t4", Payload: mustJSON(ProviderEntry{ID: "pc2", Kind: "openai", Name: "PC-alias", BaseURL: "https://c.example/v1/", Keys: []string{keyC}})},
		{EntityID: "provider:pd", Kind: "provider", HLC: "t5", Payload: mustJSON(ProviderEntry{ID: "pd", Kind: "openai", Name: "PD", BaseURL: "https://d.example/v1", Keys: []string{keyD}})},
		{EntityID: "provider:pe", Kind: "provider", HLC: "t6", Payload: mustJSON(ProviderEntry{ID: "pe", Kind: "openai", Name: "PE", BaseURL: "https://e.example/v1", Keys: []string{keyE}})},
	}, "phone-b")
	if err != nil {
		t.Fatalf("s3 phone-b: %v", err)
	}
	if sum := s3.Summary(); sum.ProviderCount != 5 || sum.TotalKeyCount != 5 || sum.DeviceCount != 2 {
		t.Fatalf("unexpected s3 summary: %+v", sum)
	}
	if repSep.ProvidersPreservedOtherDevices != 2 || repSep.ProvidersAdded != 2 || repSep.ProvidersMerged != 1 || repSep.KeysAdded != 2 || repSep.KeysDeduplicated != 1 || repSep.KeysTotal != 5 {
		t.Fatalf("unexpected repSep: %+v", repSep)
	}
	if s3.ResolveProviderID("pc2") != "pc" {
		t.Fatalf("expected pc2 aliased to pc, got %q", s3.ResolveProviderID("pc2"))
	}

	// 4. Same-device distinct providers sharing base_url and name must stay distinct.
	s4, _ := NewStore("", ModeRAMOnly)
	_, _, err = s4.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:same-1", Kind: "provider", Payload: mustJSON(ProviderEntry{ID: "same-1", Kind: "openai", Name: "OpenAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyA, keyA}})},
		{EntityID: "provider:same-2", Kind: "provider", Payload: mustJSON(ProviderEntry{ID: "same-2", Kind: "openai", Name: "OpenAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyA, keyB}})},
	}, "phone-a")
	if err != nil {
		t.Fatalf("s4 same-device: %v", err)
	}
	if sum := s4.Summary(); sum.ProviderCount != 2 || sum.TotalKeyCount != 3 || sum.DeviceCount != 1 {
		t.Fatalf("expected same-device distinct providers kept separate (2 providers, 3 keys), got %+v", sum)
	}
}

func TestDeviceScopedRemovalGlobalRevokeAndCrossDeviceAssetPreservation(t *testing.T) {
	mustJSON := func(v any) json.RawMessage {
		b, _ := json.Marshal(v)
		return b
	}
	const (
		keyA = "sk-rem-alpha-111111"
		keyB = "sk-rem-bravo-222222"
		keyC = "sk-rem-charlie-333333"
		keyD = "sk-rem-delta-444444"
		keyE = "sk-rem-echo-555555"
	)

	s, _ := NewStore("", ModeRAMOnly)
	_, _, err := s.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:p1", Kind: "provider", HLC: "t1", Payload: mustJSON(ProviderEntry{ID: "p1", Kind: "openai", Name: "OAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyA, keyB, keyC}})},
		{EntityID: "mcp:m1", Kind: "mcp", HLC: "t1", Payload: mustJSON(MCPEntry{ID: "m1", Name: "MCP1", URL: "https://mcp.example/a/", Transport: "streamableHttp", Enabled: true})},
		{EntityID: "skill:sk1", Kind: "skill", HLC: "t1", Payload: mustJSON(SkillEntry{ID: "sk1", Slug: "review", Title: "Review", Content: "Same body"})},
		{EntityID: "github_auth:default", Kind: "github_auth", HLC: "t1", Payload: mustJSON(GitHubAuthEntry{Token: "ghp_phone_a_token_12345", Username: "alice"})},
	}, "phone-a")
	if err != nil {
		t.Fatalf("phone-a snapshot: %v", err)
	}

	// Phone B pushes overlapping provider + duplicate MCP (different ID, normalized URL+Transport) + duplicate Skill (same slug+content) + NO GitHubAuth.
	_, _, err = s.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:p1", Kind: "provider", HLC: "t2", Payload: mustJSON(ProviderEntry{ID: "p1", Kind: "openai", Name: "OAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyC, keyD, keyE}})},
		{EntityID: "mcp:m2", Kind: "mcp", HLC: "t2", Payload: mustJSON(MCPEntry{ID: "m2", Name: "MCP1 Dup", URL: "https://MCP.EXAMPLE:443/a", Transport: "streamablehttp", Enabled: true})},
		{EntityID: "skill:sk2", Kind: "skill", HLC: "t2", Payload: mustJSON(SkillEntry{ID: "sk2", Slug: "REVIEW", Title: "Review Copy", Content: "Same body"})},
	}, "phone-b")
	if err != nil {
		t.Fatalf("phone-b snapshot: %v", err)
	}
	if sum := s.Summary(); sum.MCPCount != 1 || sum.SkillCount != 1 || !sum.HasGitHubAuth {
		t.Fatalf("expected MCP/Skill deduped and GitHubAuth preserved from phone-a, got %+v", sum)
	}

	// Device A removes keyA -> [B,C,D,E].
	if _, _, err := s.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:p1", Kind: "provider", HLC: "t3", Payload: mustJSON(ProviderEntry{ID: "p1", Kind: "openai", Name: "OAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyB, keyC}})},
	}, "phone-a"); err != nil {
		t.Fatalf("phone-a remove A: %v", err)
	}
	if p, _ := s.GetProvider("p1"); !slices.Equal(p.Keys, []string{keyB, keyC, keyD, keyE}) {
		t.Fatalf("after A removed keyA, got keys=%v", p.Keys)
	}

	// Device A removes keyC -> keyC MUST be retained via phone-b!
	if _, _, err := s.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:p1", Kind: "provider", HLC: "t4", Payload: mustJSON(ProviderEntry{ID: "p1", Kind: "openai", Name: "OAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyB}})},
	}, "phone-a"); err != nil {
		t.Fatalf("phone-a remove C: %v", err)
	}
	if p, _ := s.GetProvider("p1"); !slices.Contains(p.Keys, keyC) || len(p.Keys) != 4 {
		t.Fatalf("expected keyC retained via phone-b, got keys=%v", p.Keys)
	}

	// Device A delta-deletes p1 -> phone-b's [C,D,E] remain!
	if _, _, _, err := s.ApplyDeltaWithReport([]SyncEntity{
		{EntityID: "provider:p1", Kind: "provider", HLC: "t5", Deleted: true},
	}, "phone-a"); err != nil {
		t.Fatalf("phone-a delta delete: %v", err)
	}
	if p, ok := s.GetProvider("p1"); !ok || !slices.Equal(p.Keys, []string{keyC, keyD, keyE}) {
		t.Fatalf("expected phone-b keys preserved after phone-a delete, ok=%v keys=%v", ok, p.Keys)
	}

	// Global Revoke clears p1 from ALL devices.
	if err := s.RevokeEntities([]string{"provider:p1"}); err != nil {
		t.Fatalf("RevokeEntities: %v", err)
	}
	if _, ok := s.GetProvider("p1"); ok {
		t.Fatal("expected p1 removed from all devices after RevokeEntities")
	}
}

func TestSmartDeltaOwnBaseHashConflictOverlapCountsAndMergeResolution(t *testing.T) {
	mustJSON := func(v any) json.RawMessage {
		b, _ := json.Marshal(v)
		return b
	}
	dir := t.TempDir()
	s, err := NewStore(dir, ModeMachineSealed)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	const (
		keyA = "sk-dlt-alpha-11111111"
		keyB = "sk-dlt-bravo-22222222"
		keyC = "sk-dlt-charlie-33333333"
		keyD = "sk-dlt-delta-44444444"
		keyE = "sk-dlt-echo-55555555"
		keyF = "sk-dlt-foxtrot-66666666"
	)

	_, _, err = s.ApplySnapshotWithReport([]SyncEntity{
		{
			EntityID:    "provider:p1",
			Kind:        "provider",
			HLC:         "2026-12-27T01:00:00Z#1",
			ContentHash: "hash-a1",
			Payload:     mustJSON(ProviderEntry{ID: "p1", Kind: "openai", Name: "OAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyA, keyB, keyC}, Headers: map[string]string{"X-A": "1"}}),
		},
	}, "phone-a")
	if err != nil {
		t.Fatalf("phone-a snapshot: %v", err)
	}
	_, _, err = s.ApplySnapshotWithReport([]SyncEntity{
		{
			EntityID:    "provider:p1",
			Kind:        "provider",
			HLC:         "2026-12-27T01:05:00Z#1",
			ContentHash: "hash-b1",
			Payload:     mustJSON(ProviderEntry{ID: "p1", Kind: "openai", Name: "OAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyC, keyD}, Headers: map[string]string{"X-B": "2"}}),
		},
	}, "phone-b")
	if err != nil {
		t.Fatalf("phone-b snapshot: %v", err)
	}

	// Phone B delta using its OWN last pushed BaseHash ("hash-b1") succeeds without false conflict.
	_, conflicts, report, err := s.ApplyDeltaWithReport([]SyncEntity{
		{
			EntityID:    "provider:p1",
			Kind:        "provider",
			HLC:         "2026-12-27T01:10:00Z#1",
			BaseHash:    "hash-b1",
			ContentHash: "hash-b2",
			Payload:     mustJSON(ProviderEntry{ID: "p1", Kind: "openai", Name: "OAI", BaseURL: "https://api.openai.com/v1", Keys: []string{keyC, keyD, keyE}}),
		},
	}, "phone-b")
	if err != nil || len(conflicts) != 0 {
		t.Fatalf("expected no false conflict with own BaseHash, err=%v conflicts=%+v", err, conflicts)
	}
	if report.KeysAdded != 1 || report.KeysDeduplicated != 2 || report.KeysTotal != 5 {
		t.Fatalf("unexpected delta merge report: %+v", report)
	}

	// Phone B delta with explicit stale BaseHash still triggers conflict WITH overlap counts.
	_, conflicts, _, err = s.ApplyDeltaWithReport([]SyncEntity{
		{
			EntityID:    "provider:p1",
			Kind:        "provider",
			HLC:         "2026-12-27T01:15:00Z#1",
			BaseHash:    "definitely-stale-hash",
			ContentHash: "hash-b3",
			Payload: mustJSON(ProviderEntry{
				ID:      "p1",
				Kind:    "openai",
				Name:    "OAI",
				BaseURL: "https://other.example/v1",
				Keys:    []string{keyC, keyF},
				Headers: map[string]string{"X-Merge": "yes"},
				Models:  []ModelEntry{{ID: "gpt-5", LocalID: "loc-merge"}},
			}),
		},
	}, "phone-b")
	if err != nil || len(conflicts) != 1 {
		t.Fatalf("expected 1 conflict on stale BaseHash, err=%v conflicts=%+v", err, conflicts)
	}
	c := conflicts[0]
	if c.ExistingKeyCount != 5 || c.IncomingKeyCount != 2 || c.SharedKeyCount != 1 || c.NewKeyCount != 1 {
		t.Fatalf("unexpected conflict overlap counts: %+v", c)
	}

	// ResolveConflict("merge") keeps existing endpoint, merges & deduplicates keys, headers, and models.
	if err := s.ResolveConflict("provider:p1", "merge"); err != nil {
		t.Fatalf("ResolveConflict(merge): %v", err)
	}
	if len(s.ListConflicts()) != 0 {
		t.Fatalf("expected conflicts cleared after merge")
	}

	// Reload from disk to verify v2 persistence preserves merged state.
	reloaded, err := NewStore(dir, ModeMachineSealed)
	if err != nil {
		t.Fatalf("reload v2 store: %v", err)
	}
	gotP, ok := reloaded.GetProvider("p1")
	if !ok {
		t.Fatal("missing p1 after reload")
	}
	if gotP.BaseURL != "https://api.openai.com/v1" {
		t.Fatalf("expected existing endpoint preserved on merge, got %q", gotP.BaseURL)
	}
	if !slices.Equal(gotP.Keys, []string{keyA, keyB, keyC, keyD, keyE, keyF}) {
		t.Fatalf("unexpected merged keys after reload: %v", gotP.Keys)
	}
	if gotP.Headers["X-A"] != "1" || gotP.Headers["X-Merge"] != "yes" {
		t.Fatalf("unexpected merged headers after reload: %+v", gotP.Headers)
	}
	if len(gotP.Models) != 1 || gotP.Models[0].LocalID != "loc-merge" {
		t.Fatalf("unexpected merged models after reload: %+v", gotP.Models)
	}

	// ProviderInventory never exposes raw secrets.
	inv := reloaded.ProviderInventory()
	invJSON, _ := json.Marshal(inv)
	for _, rawSecret := range []string{keyA, keyB, keyC, keyD, keyE, keyF} {
		if strings.Contains(string(invJSON), rawSecret) {
			t.Fatalf("ProviderInventory leaked secret %q in %s", rawSecret, invJSON)
		}
	}
}

func TestV1ToV2VaultMigration(t *testing.T) {
	dir := t.TempDir()
	vmkPath := filepath.Join(dir, vmkFileName)
	vmk, err := loadOrCreateVMK(vmkPath)
	if err != nil {
		t.Fatalf("loadOrCreateVMK: %v", err)
	}

	const legacyKey = "sk-legacy-v1-key-998877"
	legacy := persistedVault{
		Version:   1,
		Revision:  7,
		UpdatedAt: 1700000000000,
		Providers: map[string]ProviderEntry{
			"legacy-oai": {
				ID:      "legacy-oai",
				Kind:    "openai",
				Name:    "Legacy OpenAI",
				BaseURL: "https://api.openai.com/v1",
				Keys:    []string{legacyKey, legacyKey},
			},
		},
		MCPs:     map[string]MCPEntry{},
		Searches: map[string]SearchEntry{},
		Skills:   map[string]SkillEntry{},
		Meta: map[string]storedEntityMeta{
			"provider:legacy-oai": {
				EntityID:     "provider:legacy-oai",
				Kind:         "provider",
				HLC:          "2026-01-01T00:00:00Z#1",
				ContentHash:  "legacy-hash-1",
				WriterDevice: "legacy-dev",
			},
		},
		Conflicts: map[string]pendingConflict{},
	}
	plain, err := json.Marshal(legacy)
	if err != nil {
		t.Fatalf("marshal legacy v1: %v", err)
	}
	block, err := aes.NewCipher(vmk)
	if err != nil {
		t.Fatalf("NewCipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("NewGCM: %v", err)
	}
	nonce := make([]byte, aesGCMNonceLen)
	_, _ = rand.Read(nonce)
	sealed := gcm.Seal(nonce, nonce, plain, []byte(vaultPersistAAD))
	if err := os.WriteFile(filepath.Join(dir, vaultFileName), sealed, 0o600); err != nil {
		t.Fatalf("write legacy vault: %v", err)
	}

	migrated, err := NewStore(dir, ModeMachineSealed)
	if err != nil {
		t.Fatalf("NewStore migrate v1->v2: %v", err)
	}
	sum := migrated.Summary()
	if sum.Revision != 7 || sum.ProviderCount != 1 || sum.TotalKeyCount != 1 || sum.DeviceCount != 1 {
		t.Fatalf("unexpected migrated v1 summary: %+v", sum)
	}
	inv := migrated.ProviderInventory()
	if len(inv) != 1 || !slices.Equal(inv[0].SourceDevices, []string{"legacy-dev"}) || inv[0].KeyCount != 1 {
		t.Fatalf("unexpected migrated inventory: %+v", inv)
	}

	// Merging a second device onto migrated v1 vault preserves legacy-dev's key!
	p2JSON, _ := json.Marshal(ProviderEntry{
		ID:      "new-uuid",
		Kind:    "openai",
		Name:    "Legacy OpenAI",
		BaseURL: "https://api.openai.com/v1/",
		Keys:    []string{legacyKey, "sk-new-v2-key-112233"},
	})
	_, rep, err := migrated.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:new-uuid", Kind: "provider", HLC: "2026-12-27T02:00:00Z#1", Payload: p2JSON},
	}, "phone-b")
	if err != nil {
		t.Fatalf("merge onto migrated v1: %v", err)
	}
	if rep.ProvidersMerged != 1 || rep.KeysAdded != 1 || rep.KeysDeduplicated != 1 || rep.KeysTotal != 2 {
		t.Fatalf("unexpected merge report after v1 migration: %+v", rep)
	}
}

func TestProviderInventoryModels(t *testing.T) {
	store, err := NewStore("", ModeRAMOnly)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	const secretKey = "sk-inv-models-secret-1234"
	pJSON, _ := json.Marshal(ProviderEntry{
		ID:      "p-models",
		Kind:    "openai",
		Name:    "Model Inv",
		BaseURL: "https://api.example.com/v1",
		Keys:    []string{secretKey},
		Models: []ModelEntry{
			{ID: "gpt-5.3-codex", DisplayName: "GPT 5.3"},
			{ID: "claude-sonnet-4", DisplayName: "Sonnet"},
			{ID: "gpt-5.3-codex", DisplayName: "Dup"},
			{ID: "   "},
		},
	})
	if _, err := store.ApplySnapshot([]SyncEntity{
		{EntityID: "provider:p-models", Kind: "provider", Payload: pJSON},
	}); err != nil {
		t.Fatalf("ApplySnapshot: %v", err)
	}
	inv := store.ProviderInventory()
	if len(inv) != 1 {
		t.Fatalf("expected 1 provider in inventory, got %+v", inv)
	}
	wantModels := []string{"gpt-5.3-codex", "claude-sonnet-4"}
	if !slices.Equal(inv[0].Models, wantModels) {
		t.Fatalf("inv[0].Models = %v, want %v", inv[0].Models, wantModels)
	}
	if inv[0].ModelCount != 4 {
		t.Fatalf("expected ModelCount=4 (raw slice length), got %d", inv[0].ModelCount)
	}
	raw, _ := json.Marshal(inv)
	if strings.Contains(string(raw), secretKey) {
		t.Fatalf("ProviderInventory leaked secret: %s", string(raw))
	}
}

