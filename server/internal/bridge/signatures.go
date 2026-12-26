package bridge

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"strings"
	"sync"
)

const sigEnvelopePrefix = "mh_sig_v1:"

// wrappedSignature encapsulates vendor-specific reasoning signatures (Anthropic
// thinking signature / redacted_thinking data or Gemini thoughtSignature) along
// with origin metadata so mid-session model or key switches never trigger 400s.
type wrappedSignature struct {
	V           int    `json:"v"`
	OriginKind  string `json:"origin_kind"`
	OriginModel string `json:"origin_model"`
	KeyDomain   string `json:"key_domain"`
	SigBlob     string `json:"sig_blob"`
	Redacted    bool   `json:"redacted,omitempty"`
}

func keyDomainHash(providerID, apiKey string) string {
	h := sha256.Sum256([]byte(providerID + ":" + apiKey))
	return hex.EncodeToString(h[:8])
}

func wrapSignatureEnvelope(originKind, originModel, keyDomain, sigBlob string, redacted bool) string {
	if sigBlob == "" {
		return ""
	}
	raw, err := json.Marshal(wrappedSignature{
		V:           1,
		OriginKind:  strings.ToLower(strings.TrimSpace(originKind)),
		OriginModel: strings.TrimSpace(originModel),
		KeyDomain:   keyDomain,
		SigBlob:     sigBlob,
		Redacted:    redacted,
	})
	if err != nil {
		return ""
	}
	return sigEnvelopePrefix + base64.RawURLEncoding.EncodeToString(raw)
}

// unwrapSignatureEnvelope returns (sigBlob, redacted, ok) ONLY when the
// envelope's origin kind, origin model, and key domain match the target call.
func unwrapSignatureEnvelope(encoded, wantKind, wantModel, wantKeyDomain string) (string, bool, bool) {
	if !strings.HasPrefix(encoded, sigEnvelopePrefix) {
		return "", false, false
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(encoded, sigEnvelopePrefix))
	if err != nil {
		return "", false, false
	}
	var ws wrappedSignature
	if err := json.Unmarshal(raw, &ws); err != nil || ws.V != 1 {
		return "", false, false
	}
	if ws.OriginKind != strings.ToLower(strings.TrimSpace(wantKind)) {
		return "", false, false
	}
	if ws.OriginModel != strings.TrimSpace(wantModel) {
		return "", false, false
	}
	if wantKeyDomain != "" && ws.KeyDomain != "" && ws.KeyDomain != wantKeyDomain {
		return "", false, false
	}
	if ws.SigBlob == "" {
		return "", false, false
	}
	return ws.SigBlob, ws.Redacted, true
}

// boundedResponseCache stores full input+output items by response_id so
// previous_response_id can be expanded into stateless input[] for any upstream.
type boundedResponseCache struct {
	mu      sync.Mutex
	maxSize int
	order   []string
	entries map[string][]any
}

func newBoundedResponseCache(maxSize int) *boundedResponseCache {
	if maxSize <= 0 {
		maxSize = 256
	}
	return &boundedResponseCache{
		maxSize: maxSize,
		entries: make(map[string][]any),
	}
}

func (c *boundedResponseCache) Put(responseID string, items []any) {
	if responseID == "" || len(items) == 0 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, exists := c.entries[responseID]; !exists {
		c.order = append(c.order, responseID)
	}
	copied := make([]any, len(items))
	copy(copied, items)
	c.entries[responseID] = copied
	for len(c.order) > c.maxSize {
		evict := c.order[0]
		c.order = c.order[1:]
		delete(c.entries, evict)
	}
}

func (c *boundedResponseCache) Get(responseID string) ([]any, bool) {
	if responseID == "" {
		return nil, false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	items, ok := c.entries[responseID]
	if !ok {
		return nil, false
	}
	copied := make([]any, len(items))
	copy(copied, items)
	return copied, true
}

// signatureSideTable caches tool-call or item thought signatures keyed by
// call_id / item_id for providers like Gemini where thoughtSignature is bound
// to a functionCall part rather than a standalone reasoning item.
type signatureSideTable struct {
	mu      sync.Mutex
	maxSize int
	order   []string
	entries map[string]string
}

func newSignatureSideTable(maxSize int) *signatureSideTable {
	if maxSize <= 0 {
		maxSize = 512
	}
	return &signatureSideTable{
		maxSize: maxSize,
		entries: make(map[string]string),
	}
}

func (t *signatureSideTable) Put(key, wrapped string) {
	if key == "" || wrapped == "" {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if _, exists := t.entries[key]; !exists {
		t.order = append(t.order, key)
	}
	t.entries[key] = wrapped
	for len(t.order) > t.maxSize {
		evict := t.order[0]
		t.order = t.order[1:]
		delete(t.entries, evict)
	}
}

func (t *signatureSideTable) Get(key string) (string, bool) {
	if key == "" {
		return "", false
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	v, ok := t.entries[key]
	return v, ok
}
