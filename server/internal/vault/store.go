package vault

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	ModeMachineSealed = "machine_sealed"
	ModeRAMOnly       = "ram_only"

	vmkFileName       = "host-seal.key"
	vaultFileName     = "secrets.vault.enc"
	vaultPersistAAD   = "mewhub-vault-store-v1"
	minScrubSecretLen = 6
)

type storedEntityMeta struct {
	EntityID     string `json:"entity_id"`
	Kind         string `json:"kind"`
	HLC          string `json:"hlc,omitempty"`
	ContentHash  string `json:"content_hash"`
	WriterDevice string `json:"writer_device,omitempty"`
}

type pendingConflict struct {
	Conflict SyncConflict `json:"conflict"`
	Incoming SyncEntity   `json:"incoming"`
}

type persistedVault struct {
	Version    int                         `json:"version"`
	Revision   int64                       `json:"revision"`
	UpdatedAt  int64                       `json:"updated_at"`
	Providers  map[string]ProviderEntry    `json:"providers"`
	MCPs       map[string]MCPEntry         `json:"mcps"`
	Searches   map[string]SearchEntry      `json:"searches"`
	Skills     map[string]SkillEntry       `json:"skills"`
	GitHubAuth *GitHubAuthEntry            `json:"github_auth,omitempty"`
	Meta       map[string]storedEntityMeta `json:"meta"`
	Conflicts  map[string]pendingConflict  `json:"conflicts"`
}

// Store holds synced provider credentials, MCP headers, search configs, and
// skills either sealed to disk with a local VMK ("machine_sealed") or strictly
// in RAM ("ram_only").
type Store struct {
	mu       sync.RWMutex
	vaultDir string
	mode     string
	locked   bool
	vmk      []byte

	revision   int64
	updatedAt  int64
	providers  map[string]ProviderEntry
	mcps       map[string]MCPEntry
	searches   map[string]SearchEntry
	skills     map[string]SkillEntry
	githubAuth *GitHubAuthEntry
	meta       map[string]storedEntityMeta
	conflicts  map[string]pendingConflict
}

// NewStore creates or opens a vault store in vaultDir using the requested mode
// ("machine_sealed" or "ram_only").
func NewStore(vaultDir string, mode string) (*Store, error) {
	mode = strings.ToLower(strings.TrimSpace(mode))
	if mode == "" {
		mode = ModeMachineSealed
	}
	if mode != ModeMachineSealed && mode != ModeRAMOnly {
		return nil, fmt.Errorf("vault: unsupported mode %q", mode)
	}

	s := &Store{
		vaultDir:  vaultDir,
		mode:      mode,
		providers: make(map[string]ProviderEntry),
		mcps:      make(map[string]MCPEntry),
		searches:  make(map[string]SearchEntry),
		skills:    make(map[string]SkillEntry),
		meta:      make(map[string]storedEntityMeta),
		conflicts: make(map[string]pendingConflict),
	}

	if mode == ModeRAMOnly {
		return s, nil
	}

	if strings.TrimSpace(vaultDir) == "" {
		return nil, errors.New("vault: vaultDir is required for machine_sealed mode")
	}
	if err := os.MkdirAll(vaultDir, 0o700); err != nil {
		return nil, fmt.Errorf("vault: create dir %q: %w", vaultDir, err)
	}

	vmk, err := loadOrCreateVMK(filepath.Join(vaultDir, vmkFileName))
	if err != nil {
		return nil, err
	}
	s.vmk = vmk

	encPath := filepath.Join(vaultDir, vaultFileName)
	if _, err := os.Stat(encPath); err == nil {
		if err := s.loadLocked(encPath); err != nil {
			return nil, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("vault: stat encrypted store: %w", err)
	}

	return s, nil
}

// Summary returns non-sensitive counts and revision metadata for the vault.
func (s *Store) Summary() VaultSummary {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return VaultSummary{
		Mode:          s.mode,
		Locked:        s.locked,
		Revision:      s.revision,
		ProviderCount: len(s.providers),
		MCPCount:      len(s.mcps),
		SearchCount:   len(s.searches),
		SkillCount:    len(s.skills),
		HasGitHubAuth: s.githubAuth != nil && strings.TrimSpace(s.githubAuth.Token) != "",
		ConflictCount: len(s.conflicts),
		UpdatedAt:     s.updatedAt,
	}
}

// ApplySnapshot atomically replaces the vault contents with entities and
// returns the new revision.
func (s *Store) ApplySnapshot(entities []SyncEntity) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	nextProviders := make(map[string]ProviderEntry)
	nextMCPs := make(map[string]MCPEntry)
	nextSearches := make(map[string]SearchEntry)
	nextSkills := make(map[string]SkillEntry)
	var nextGitHubAuth *GitHubAuthEntry
	nextMeta := make(map[string]storedEntityMeta)

	for _, e := range entities {
		if e.Deleted {
			continue
		}
		kind := normalizeEntityKind(e.Kind)
		entityID := strings.TrimSpace(e.EntityID)
		hash := ensureContentHash(e)
		switch kind {
		case "provider":
			var entry ProviderEntry
			if err := json.Unmarshal(e.Payload, &entry); err != nil {
				return s.revision, fmt.Errorf("vault: decode provider %q: %w", entityID, err)
			}
			if entry.ID == "" {
				entry.ID = stripKindPrefix(entityID, "provider")
			}
			if entityID == "" {
				entityID = entry.ID
			}
			nextProviders[entry.ID] = cloneProvider(entry)
			nextMeta[entityID] = storedEntityMeta{
				EntityID:     entityID,
				Kind:         kind,
				HLC:          e.HLC,
				ContentHash:  hash,
				WriterDevice: e.WriterDevice,
			}
		case "mcp":
			var entry MCPEntry
			if err := json.Unmarshal(e.Payload, &entry); err != nil {
				return s.revision, fmt.Errorf("vault: decode mcp %q: %w", entityID, err)
			}
			if entry.ID == "" {
				entry.ID = stripKindPrefix(entityID, "mcp")
			}
			if entityID == "" {
				entityID = entry.ID
			}
			nextMCPs[entry.ID] = cloneMCP(entry)
			nextMeta[entityID] = storedEntityMeta{
				EntityID:     entityID,
				Kind:         kind,
				HLC:          e.HLC,
				ContentHash:  hash,
				WriterDevice: e.WriterDevice,
			}
		case "search":
			var entry SearchEntry
			if err := json.Unmarshal(e.Payload, &entry); err != nil {
				return s.revision, fmt.Errorf("vault: decode search %q: %w", entityID, err)
			}
			if entry.ID == "" {
				entry.ID = stripKindPrefix(entityID, "search")
				if entry.ID == "" {
					entry.ID = "default"
				}
			}
			if entityID == "" {
				entityID = entry.ID
			}
			nextSearches[entry.ID] = entry
			nextMeta[entityID] = storedEntityMeta{
				EntityID:     entityID,
				Kind:         kind,
				HLC:          e.HLC,
				ContentHash:  hash,
				WriterDevice: e.WriterDevice,
			}
		case "skill":
			var entry SkillEntry
			if err := json.Unmarshal(e.Payload, &entry); err != nil {
				return s.revision, fmt.Errorf("vault: decode skill %q: %w", entityID, err)
			}
			if entry.ID == "" {
				entry.ID = stripKindPrefix(entityID, "skill")
			}
			if entityID == "" {
				entityID = entry.ID
			}
			nextSkills[entry.ID] = entry
			nextMeta[entityID] = storedEntityMeta{
				EntityID:     entityID,
				Kind:         kind,
				HLC:          e.HLC,
				ContentHash:  hash,
				WriterDevice: e.WriterDevice,
			}
		case "github_auth":
			var entry GitHubAuthEntry
			if err := json.Unmarshal(e.Payload, &entry); err != nil {
				return s.revision, fmt.Errorf("vault: decode github_auth %q: %w", entityID, err)
			}
			if entityID == "" {
				entityID = "github_auth:default"
			}
			if strings.TrimSpace(entry.Token) != "" {
				cp := entry
				nextGitHubAuth = &cp
			} else {
				nextGitHubAuth = nil
			}
			nextMeta[entityID] = storedEntityMeta{
				EntityID:     entityID,
				Kind:         kind,
				HLC:          e.HLC,
				ContentHash:  hash,
				WriterDevice: e.WriterDevice,
			}
		default:
			return s.revision, fmt.Errorf("vault: unsupported entity kind %q", e.Kind)
		}
	}

	s.providers = nextProviders
	s.mcps = nextMCPs
	s.searches = nextSearches
	s.skills = nextSkills
	s.githubAuth = nextGitHubAuth
	s.meta = nextMeta
	s.conflicts = make(map[string]pendingConflict)
	s.revision++
	s.updatedAt = time.Now().UnixMilli()

	if err := s.persistLocked(); err != nil {
		return s.revision, err
	}
	return s.revision, nil
}

// ApplyDelta applies incremental entity mutations and returns the new revision
// plus any multi-device write conflicts detected during merge.
func (s *Store) ApplyDelta(entities []SyncEntity) (int64, []SyncConflict, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	var detected []SyncConflict
	nowMs := time.Now().UnixMilli()

	for _, raw := range entities {
		e := raw
		e.Kind = normalizeEntityKind(e.Kind)
		e.EntityID = strings.TrimSpace(e.EntityID)
		e.ContentHash = ensureContentHash(e)

		if e.EntityID == "" {
			return s.revision, detected, errors.New("vault: delta entity missing entity_id")
		}

		if existingMeta, exists := s.meta[e.EntityID]; exists {
			diffContent := e.ContentHash != existingMeta.ContentHash
			diffDevice := e.WriterDevice != "" && existingMeta.WriterDevice != "" && e.WriterDevice != existingMeta.WriterDevice
			baseMismatch := e.BaseHash != "" && existingMeta.ContentHash != "" && e.BaseHash != existingMeta.ContentHash
			staleHLC := e.BaseHash == "" && e.HLC != "" && existingMeta.HLC != "" && e.HLC < existingMeta.HLC

			if diffContent && diffDevice && (baseMismatch || staleHLC) {
				conflict := SyncConflict{
					EntityID:       e.EntityID,
					Kind:           e.Kind,
					ExistingMask:   s.maskExistingLocked(e.EntityID, existingMeta.Kind),
					IncomingMask:   maskIncomingEntity(e),
					ExistingDevice: existingMeta.WriterDevice,
					IncomingDevice: e.WriterDevice,
					DetectedAt:     nowMs,
				}
				s.conflicts[e.EntityID] = pendingConflict{
					Conflict: conflict,
					Incoming: e,
				}
				detected = append(detected, conflict)
				continue
			}
		}

		if err := s.applySingleEntityLocked(e); err != nil {
			return s.revision, detected, err
		}
		delete(s.conflicts, e.EntityID)
	}

	s.revision++
	s.updatedAt = nowMs
	if err := s.persistLocked(); err != nil {
		return s.revision, detected, err
	}
	return s.revision, detected, nil
}

// RevokeEntities deletes all entities matching any of entityIDs from the vault.
func (s *Store) RevokeEntities(entityIDs []string) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	for _, id := range entityIDs {
		id = strings.TrimSpace(id)
		if id == "" {
			continue
		}
		s.deleteByIDLocked(id)
	}

	s.revision++
	s.updatedAt = time.Now().UnixMilli()
	return s.persistLocked()
}

// Wipe destroys all in-memory and on-disk vault data and returns a signed receipt.
func (s *Store) Wipe(nodeSigner ed25519.PrivateKey) (WipeReceipt, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	cleared := len(s.providers) + len(s.mcps) + len(s.searches) + len(s.skills)
	if s.githubAuth != nil {
		cleared++
	}
	s.providers = make(map[string]ProviderEntry)
	s.mcps = make(map[string]MCPEntry)
	s.searches = make(map[string]SearchEntry)
	s.skills = make(map[string]SkillEntry)
	s.githubAuth = nil
	s.meta = make(map[string]storedEntityMeta)
	s.conflicts = make(map[string]pendingConflict)
	s.revision++
	wipedAt := time.Now().UnixMilli()
	s.updatedAt = wipedAt

	if s.mode == ModeMachineSealed && s.vaultDir != "" {
		_ = secureRemoveFile(filepath.Join(s.vaultDir, vaultFileName))
		_ = secureRemoveFile(filepath.Join(s.vaultDir, vmkFileName))
		zeroBytes(s.vmk)
		s.vmk = nil
	}

	receipt := WipeReceipt{
		WipedAt:         wipedAt,
		EntitiesCleared: cleared,
		Mode:            s.mode,
	}
	if len(nodeSigner) == ed25519.PrivateKeySize {
		msg := fmt.Sprintf("mewhub-wipe-v1:%d:%d:%s", receipt.WipedAt, receipt.EntitiesCleared, receipt.Mode)
		sig := ed25519.Sign(nodeSigner, []byte(msg))
		receipt.Sig = base64.RawURLEncoding.EncodeToString(sig)
	}
	return receipt, nil
}

// GetProvider returns a deep copy of the provider with the given ID.
func (s *Store) GetProvider(id string) (ProviderEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	p, ok := s.providers[id]
	if !ok {
		return ProviderEntry{}, false
	}
	return cloneProvider(p), true
}

// ListProviders returns all active providers sorted by ID.
func (s *Store) ListProviders() []ProviderEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]ProviderEntry, 0, len(s.providers))
	for _, p := range s.providers {
		out = append(out, cloneProvider(p))
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// GetMCP returns a deep copy of the MCP server with the given ID.
func (s *Store) GetMCP(id string) (MCPEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	m, ok := s.mcps[id]
	if !ok {
		return MCPEntry{}, false
	}
	return cloneMCP(m), true
}

// ListMCPs returns all active MCP entries sorted by ID.
func (s *Store) ListMCPs() []MCPEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]MCPEntry, 0, len(s.mcps))
	for _, m := range s.mcps {
		out = append(out, cloneMCP(m))
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// GetSearch returns the active search configuration (deterministically first by ID).
func (s *Store) GetSearch() (SearchEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if len(s.searches) == 0 {
		return SearchEntry{}, false
	}
	keys := make([]string, 0, len(s.searches))
	for k := range s.searches {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return s.searches[keys[0]], true
}

// ListSkills returns all active skills sorted by ID.
func (s *Store) ListSkills() []SkillEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]SkillEntry, 0, len(s.skills))
	for _, sk := range s.skills {
		out = append(out, sk)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// GetGitHubAuth returns a copy of the synced GitHub PAT and metadata if configured.
func (s *Store) GetGitHubAuth() (GitHubAuthEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.githubAuth == nil || strings.TrimSpace(s.githubAuth.Token) == "" {
		return GitHubAuthEntry{}, false
	}
	return *s.githubAuth, true
}

// ListConflicts returns all unresolved sync conflicts sorted by EntityID.
func (s *Store) ListConflicts() []SyncConflict {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]SyncConflict, 0, len(s.conflicts))
	for _, pc := range s.conflicts {
		out = append(out, pc.Conflict)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].EntityID < out[j].EntityID })
	return out
}

// ResolveConflict resolves an active conflict by entityID using one of:
// "keep_existing" (or "existing"/"local"), "keep_incoming" (or "incoming"/"remote"),
// or "delete".
func (s *Store) ResolveConflict(entityID, resolution string) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	pc, ok := s.conflicts[entityID]
	if !ok {
		return fmt.Errorf("vault: conflict %q not found", entityID)
	}

	switch strings.ToLower(strings.TrimSpace(resolution)) {
	case "keep_existing", "existing", "local":
		delete(s.conflicts, entityID)
	case "keep_incoming", "incoming", "remote":
		if err := s.applySingleEntityLocked(pc.Incoming); err != nil {
			return err
		}
		delete(s.conflicts, entityID)
	case "delete", "revoke":
		s.deleteByIDLocked(entityID)
		delete(s.conflicts, entityID)
	default:
		return fmt.Errorf("vault: unknown conflict resolution %q", resolution)
	}

	s.revision++
	s.updatedAt = time.Now().UnixMilli()
	return s.persistLocked()
}

// AllActiveSecrets returns a deduplicated list of all secret material currently
// held in the vault for feeding into Scrubber.
func (s *Store) AllActiveSecrets() []string {
	s.mu.RLock()
	defer s.mu.RUnlock()

	seen := make(map[string]struct{})
	add := func(v string) {
		v = strings.TrimSpace(v)
		if len(v) < minScrubSecretLen {
			return
		}
		seen[v] = struct{}{}
		// Also extract token portion from "Bearer <token>" or "Basic <token>".
		lower := strings.ToLower(v)
		for _, prefix := range []string{"bearer ", "basic ", "token "} {
			if strings.HasPrefix(lower, prefix) {
				tok := strings.TrimSpace(v[len(prefix):])
				if len(tok) >= minScrubSecretLen {
					seen[tok] = struct{}{}
				}
			}
		}
	}

	for _, p := range s.providers {
		for _, k := range p.Keys {
			add(k)
		}
		for _, v := range p.SecretHeaders {
			add(v)
		}
		for k, v := range p.Headers {
			if isSensitiveHeaderName(k) {
				add(v)
			}
		}
		for _, m := range p.Models {
			for k, v := range m.Headers {
				if isSensitiveHeaderName(k) {
					add(v)
				}
			}
		}
	}

	for _, m := range s.mcps {
		for k, v := range m.Headers {
			if isSensitiveHeaderName(k) || len(strings.TrimSpace(v)) >= 12 {
				add(v)
			}
		}
	}

	for _, se := range s.searches {
		add(se.APIKey)
	}

	if s.githubAuth != nil {
		add(s.githubAuth.Token)
	}

	out := make([]string, 0, len(seen))
	for k := range seen {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func (s *Store) applySingleEntityLocked(e SyncEntity) error {
	kind := normalizeEntityKind(e.Kind)
	entityID := strings.TrimSpace(e.EntityID)

	if e.Deleted {
		s.deleteByIDLocked(entityID)
		return nil
	}

	switch kind {
	case "provider":
		var entry ProviderEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return fmt.Errorf("vault: decode provider %q: %w", entityID, err)
		}
		if entry.ID == "" {
			entry.ID = stripKindPrefix(entityID, "provider")
		}
		s.providers[entry.ID] = cloneProvider(entry)
	case "mcp":
		var entry MCPEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return fmt.Errorf("vault: decode mcp %q: %w", entityID, err)
		}
		if entry.ID == "" {
			entry.ID = stripKindPrefix(entityID, "mcp")
		}
		s.mcps[entry.ID] = cloneMCP(entry)
	case "search":
		var entry SearchEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return fmt.Errorf("vault: decode search %q: %w", entityID, err)
		}
		if entry.ID == "" {
			entry.ID = stripKindPrefix(entityID, "search")
			if entry.ID == "" {
				entry.ID = "default"
			}
		}
		s.searches[entry.ID] = entry
	case "skill":
		var entry SkillEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return fmt.Errorf("vault: decode skill %q: %w", entityID, err)
		}
		if entry.ID == "" {
			entry.ID = stripKindPrefix(entityID, "skill")
		}
		s.skills[entry.ID] = entry
	case "github_auth":
		var entry GitHubAuthEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return fmt.Errorf("vault: decode github_auth %q: %w", entityID, err)
		}
		if strings.TrimSpace(entry.Token) != "" {
			cp := entry
			s.githubAuth = &cp
		} else {
			s.githubAuth = nil
		}
	default:
		return fmt.Errorf("vault: unsupported entity kind %q", e.Kind)
	}

	s.meta[entityID] = storedEntityMeta{
		EntityID:     entityID,
		Kind:         kind,
		HLC:          e.HLC,
		ContentHash:  ensureContentHash(e),
		WriterDevice: e.WriterDevice,
	}
	return nil
}

func (s *Store) deleteByIDLocked(id string) {
	if meta, ok := s.meta[id]; ok && meta.Kind == "github_auth" {
		s.githubAuth = nil
	}
	lowID := strings.ToLower(id)
	if lowID == "github_auth" || strings.HasPrefix(lowID, "github_auth:") {
		s.githubAuth = nil
	}
	delete(s.meta, id)
	delete(s.conflicts, id)
	rawProvider := stripKindPrefix(id, "provider")
	rawMCP := stripKindPrefix(id, "mcp")
	rawSearch := stripKindPrefix(id, "search")
	rawSkill := stripKindPrefix(id, "skill")

	delete(s.providers, id)
	delete(s.providers, rawProvider)
	delete(s.mcps, id)
	delete(s.mcps, rawMCP)
	delete(s.searches, id)
	delete(s.searches, rawSearch)
	delete(s.skills, id)
	delete(s.skills, rawSkill)
}

func (s *Store) maskExistingLocked(entityID, kind string) string {
	switch normalizeEntityKind(kind) {
	case "provider":
		id := stripKindPrefix(entityID, "provider")
		if p, ok := s.providers[id]; ok {
			return maskProvider(p)
		}
		if p, ok := s.providers[entityID]; ok {
			return maskProvider(p)
		}
	case "mcp":
		id := stripKindPrefix(entityID, "mcp")
		if m, ok := s.mcps[id]; ok {
			return fmt.Sprintf("mcp:%s (%s)", m.Name, m.URL)
		}
		if m, ok := s.mcps[entityID]; ok {
			return fmt.Sprintf("mcp:%s (%s)", m.Name, m.URL)
		}
	case "search":
		id := stripKindPrefix(entityID, "search")
		if se, ok := s.searches[id]; ok {
			return fmt.Sprintf("search:%s key=%s", se.Type, maskSecret(se.APIKey))
		}
		if se, ok := s.searches[entityID]; ok {
			return fmt.Sprintf("search:%s key=%s", se.Type, maskSecret(se.APIKey))
		}
	case "skill":
		id := stripKindPrefix(entityID, "skill")
		if sk, ok := s.skills[id]; ok {
			return fmt.Sprintf("skill:%s (%s)", sk.Slug, sk.Title)
		}
		if sk, ok := s.skills[entityID]; ok {
			return fmt.Sprintf("skill:%s (%s)", sk.Slug, sk.Title)
		}
	case "github_auth":
		if s.githubAuth != nil {
			return fmt.Sprintf("github_auth:%s token=%s", s.githubAuth.Username, maskSecret(s.githubAuth.Token))
		}
	}
	return fmt.Sprintf("%s:%s", kind, entityID)
}

func maskIncomingEntity(e SyncEntity) string {
	if e.Deleted {
		return "deleted"
	}
	switch normalizeEntityKind(e.Kind) {
	case "provider":
		var p ProviderEntry
		if json.Unmarshal(e.Payload, &p) == nil {
			return maskProvider(p)
		}
	case "mcp":
		var m MCPEntry
		if json.Unmarshal(e.Payload, &m) == nil {
			return fmt.Sprintf("mcp:%s (%s)", m.Name, m.URL)
		}
	case "search":
		var se SearchEntry
		if json.Unmarshal(e.Payload, &se) == nil {
			return fmt.Sprintf("search:%s key=%s", se.Type, maskSecret(se.APIKey))
		}
	case "skill":
		var sk SkillEntry
		if json.Unmarshal(e.Payload, &sk) == nil {
			return fmt.Sprintf("skill:%s (%s)", sk.Slug, sk.Title)
		}
	case "github_auth":
		var gh GitHubAuthEntry
		if json.Unmarshal(e.Payload, &gh) == nil {
			return fmt.Sprintf("github_auth:%s token=%s", gh.Username, maskSecret(gh.Token))
		}
	}
	return fmt.Sprintf("%s:%s", e.Kind, e.EntityID)
}

func maskProvider(p ProviderEntry) string {
	keySummary := "no-key"
	if len(p.Keys) > 0 {
		keySummary = fmt.Sprintf("%d key(s), first=%s", len(p.Keys), maskSecret(p.Keys[0]))
	}
	return fmt.Sprintf("provider:%s (%s, %s)", p.Name, p.BaseURL, keySummary)
}

func maskSecret(s string) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return "(empty)"
	}
	if len(s) <= 8 {
		return "***"
	}
	return s[:4] + "***" + s[len(s)-4:]
}

func (s *Store) persistLocked() error {
	if s.mode != ModeMachineSealed {
		return nil
	}
	if len(s.vmk) != aes256KeyLen {
		vmk, err := loadOrCreateVMK(filepath.Join(s.vaultDir, vmkFileName))
		if err != nil {
			return err
		}
		s.vmk = vmk
	}

	payload := persistedVault{
		Version:    1,
		Revision:   s.revision,
		UpdatedAt:  s.updatedAt,
		Providers:  s.providers,
		MCPs:       s.mcps,
		Searches:   s.searches,
		Skills:     s.skills,
		GitHubAuth: s.githubAuth,
		Meta:       s.meta,
		Conflicts:  s.conflicts,
	}
	plain, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("vault: marshal state: %w", err)
	}
	defer zeroBytes(plain)

	block, err := aes.NewCipher(s.vmk)
	if err != nil {
		return fmt.Errorf("vault: init AES cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return fmt.Errorf("vault: init AES-GCM: %w", err)
	}
	nonce := make([]byte, aesGCMNonceLen)
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return fmt.Errorf("vault: generate persist nonce: %w", err)
	}
	sealed := gcm.Seal(nonce, nonce, plain, []byte(vaultPersistAAD))

	target := filepath.Join(s.vaultDir, vaultFileName)
	return atomicWriteFile(target, sealed, 0o600)
}

func (s *Store) loadLocked(encPath string) error {
	data, err := os.ReadFile(encPath)
	if err != nil {
		return fmt.Errorf("vault: read %q: %w", encPath, err)
	}
	if len(data) < aesGCMNonceLen+16 {
		return errors.New("vault: corrupted encrypted vault file")
	}

	block, err := aes.NewCipher(s.vmk)
	if err != nil {
		return fmt.Errorf("vault: init AES cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return fmt.Errorf("vault: init AES-GCM: %w", err)
	}
	plain, err := gcm.Open(nil, data[:aesGCMNonceLen], data[aesGCMNonceLen:], []byte(vaultPersistAAD))
	if err != nil {
		return fmt.Errorf("vault: decrypt encrypted store: %w", err)
	}
	defer zeroBytes(plain)

	var pv persistedVault
	if err := json.Unmarshal(plain, &pv); err != nil {
		return fmt.Errorf("vault: decode decrypted store: %w", err)
	}

	s.revision = pv.Revision
	s.updatedAt = pv.UpdatedAt
	if pv.Providers != nil {
		s.providers = pv.Providers
	}
	if pv.MCPs != nil {
		s.mcps = pv.MCPs
	}
	if pv.Searches != nil {
		s.searches = pv.Searches
	}
	if pv.Skills != nil {
		s.skills = pv.Skills
	}
	s.githubAuth = pv.GitHubAuth
	if pv.Meta != nil {
		s.meta = pv.Meta
	}
	if pv.Conflicts != nil {
		s.conflicts = pv.Conflicts
	}
	return nil
}

func loadOrCreateVMK(path string) ([]byte, error) {
	if data, err := os.ReadFile(path); err == nil {
		if len(data) == aes256KeyLen {
			return data, nil
		}
		// Also tolerate hex-encoded or base64-encoded VMKs written by external tools.
		trimmed := strings.TrimSpace(string(data))
		if raw, err := hex.DecodeString(trimmed); err == nil && len(raw) == aes256KeyLen {
			return raw, nil
		}
		if raw, err := decodeBase64Flex(trimmed); err == nil && len(raw) == aes256KeyLen {
			return raw, nil
		}
		return nil, fmt.Errorf("vault: invalid VMK length in %q", path)
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("vault: read VMK %q: %w", path, err)
	}

	vmk := make([]byte, aes256KeyLen)
	if _, err := io.ReadFull(rand.Reader, vmk); err != nil {
		return nil, fmt.Errorf("vault: generate VMK: %w", err)
	}
	if err := atomicWriteFile(path, vmk, 0o600); err != nil {
		return nil, fmt.Errorf("vault: write VMK: %w", err)
	}
	return vmk, nil
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".mewhub-vault-*.tmp")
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

func secureRemoveFile(path string) error {
	info, err := os.Stat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if f, err := os.OpenFile(path, os.O_WRONLY, 0); err == nil {
		zeros := make([]byte, info.Size())
		_, _ = f.WriteAt(zeros, 0)
		_ = f.Sync()
		_ = f.Close()
	}
	return os.Remove(path)
}

func normalizeEntityKind(kind string) string {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "provider", "providers":
		return "provider"
	case "mcp", "mcps", "mcp_server":
		return "mcp"
	case "search", "search_engine":
		return "search"
	case "skill", "skills", "prompt":
		return "skill"
	case "github_auth", "github", "gh_auth":
		return "github_auth"
	default:
		return strings.ToLower(strings.TrimSpace(kind))
	}
}

func stripKindPrefix(entityID, kind string) string {
	prefix := kind + ":"
	if strings.HasPrefix(strings.ToLower(entityID), prefix) {
		return entityID[len(prefix):]
	}
	return entityID
}

func ensureContentHash(e SyncEntity) string {
	if strings.TrimSpace(e.ContentHash) != "" {
		return strings.TrimSpace(e.ContentHash)
	}
	h := sha256.New()
	_, _ = io.WriteString(h, normalizeEntityKind(e.Kind))
	_, _ = io.WriteString(h, ":")
	if e.Deleted {
		_, _ = io.WriteString(h, "deleted")
	} else {
		_, _ = h.Write(e.Payload)
	}
	return hex.EncodeToString(h.Sum(nil))
}

func isSensitiveHeaderName(name string) bool {
	l := strings.ToLower(strings.TrimSpace(name))
	for _, needle := range []string{"authorization", "api-key", "apikey", "token", "secret", "cookie", "passwd", "password", "auth"} {
		if strings.Contains(l, needle) {
			return true
		}
	}
	return false
}

func cloneProvider(p ProviderEntry) ProviderEntry {
	out := p
	if p.Headers != nil {
		out.Headers = maps.Clone(p.Headers)
	}
	if p.SecretHeaders != nil {
		out.SecretHeaders = maps.Clone(p.SecretHeaders)
	}
	if p.Keys != nil {
		out.Keys = append([]string(nil), p.Keys...)
	}
	if p.Models != nil {
		out.Models = make([]ModelEntry, len(p.Models))
		for i, m := range p.Models {
			out.Models[i] = cloneModel(m)
		}
	}
	if p.CustomBodies != nil {
		out.CustomBodies = deepCloneMap(p.CustomBodies)
	}
	return out
}

func cloneModel(m ModelEntry) ModelEntry {
	out := m
	if m.Headers != nil {
		out.Headers = maps.Clone(m.Headers)
	}
	if m.CustomBodies != nil {
		out.CustomBodies = deepCloneMap(m.CustomBodies)
	}
	return out
}

func cloneMCP(m MCPEntry) MCPEntry {
	out := m
	if m.DisabledTools != nil {
		out.DisabledTools = append([]string(nil), m.DisabledTools...)
	}
	if m.Headers != nil {
		out.Headers = maps.Clone(m.Headers)
	}
	return out
}

func deepCloneMap(src map[string]any) map[string]any {
	if src == nil {
		return nil
	}
	raw, err := json.Marshal(src)
	if err != nil {
		return maps.Clone(src)
	}
	var dst map[string]any
	if err := json.Unmarshal(raw, &dst); err != nil {
		return maps.Clone(src)
	}
	return dst
}
