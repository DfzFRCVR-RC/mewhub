package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/notify"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
	"github.com/mizaawa/mewhub/server/internal/updater"
	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

func (s *Server) handleHealthz(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"status":  "ok",
		"node_id": s.cfg.NodeID,
	})
}

func (s *Server) handleReadyz(w http.ResponseWriter, _ *http.Request) {
	if s.draining.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status": "draining",
		})
		return
	}
	if err := s.store.DB().Ping(); err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status": "db_unhealthy",
			"error":  err.Error(),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"status":        "ready",
		"security_tier": string(s.sandboxProbe.Tier),
	})
}

func (s *Server) handleAuthConnect(w http.ResponseWriter, r *http.Request) {
	var req auth.ConnectRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	clientIP := auth.ClientIP(r, s.cfg.BehindProxy)
	resp, retryAfter, err := s.auth.Connect(clientIP, req)
	if err != nil {
		switch {
		case errors.Is(err, auth.ErrIPBanned), errors.Is(err, auth.ErrRateLimited):
			if retryAfter > 0 {
				w.Header().Set("Retry-After", strconv.Itoa(int(retryAfter.Seconds())+1))
			}
			writeError(w, http.StatusTooManyRequests, err.Error())
		case errors.Is(err, auth.ErrInvalidSecret):
			writeError(w, http.StatusUnauthorized, err.Error())
		default:
			writeError(w, http.StatusBadRequest, err.Error())
		}
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAuthRefresh(w http.ResponseWriter, r *http.Request) {
	resp, err := s.auth.RefreshToken(r)
	if err != nil {
		status := http.StatusUnauthorized
		if errors.Is(err, auth.ErrDeviceRevoked) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleCapabilities(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	writeJSON(w, http.StatusOK, s.CapabilitiesPayload())
}

func (s *Server) handleListDevices(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	devs, err := s.auth.ListDevices()
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": devs})
}

func (s *Server) handleRevokeDevice(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	id := r.PathValue("device_id")
	if err := s.auth.RevokeDevice(id); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"revoked": true, "device_id": id})
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	s.transport.ServeWS(w, r, dev.DeviceID)
}

func (s *Server) handleSSE(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	s.transport.ServeSSE(w, r)
}

func (s *Server) handleRPC(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	s.transport.ServeRPC(w, r, dev.DeviceID)
}

// --- Sessions & Approvals ---

func (s *Server) handleListSessions(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	inc := r.URL.Query().Get("include_archived") == "1"
	list, err := s.store.ListSessions(inc)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"sessions": list})
}

func (s *Server) handleCreateSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		WorkspaceID     string `json:"workspace_id"`
		Title           string `json:"title"`
		EngineID        string `json:"engine_id"`
		ModelRef        string `json:"model_ref"`
		ApprovalPolicy  string `json:"approval_policy"`
		ReasoningEffort string `json:"reasoning_effort"`
		ExecutionTier   string `json:"execution_tier"`
		Pinned          bool   `json:"pinned"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	sess, err := s.createSessionWithOpts(req.WorkspaceID, req.Title, req.EngineID, req.ModelRef, req.ApprovalPolicy, req.ReasoningEffort, req.ExecutionTier, req.Pinned)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, sess)
}

func (s *Server) handleGetSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	sess, err := s.store.GetSession(sid)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	approvals, _ := s.store.ListPendingApprovals(sid)
	writeJSON(w, http.StatusOK, map[string]any{
		"session":           sess,
		"pending_approvals": approvals,
	})
}

func (s *Server) handleUpdateSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Title           *string `json:"title"`
		ModelRef        *string `json:"model_ref"`
		ApprovalPolicy  *string `json:"approval_policy"`
		ReasoningEffort *string `json:"reasoning_effort"`
		ExecutionTier   *string `json:"execution_tier"`
		Pinned          *bool   `json:"pinned"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	updated, err := s.updateSessionFields(sid, protocol.SessionUpdate{
		Title:           req.Title,
		ModelRef:        req.ModelRef,
		ApprovalPolicy:  req.ApprovalPolicy,
		ReasoningEffort: req.ReasoningEffort,
		ExecutionTier:   req.ExecutionTier,
		Pinned:          req.Pinned,
	})
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handleArchiveSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	_ = s.hardKillSession(r.Context(), sid)
	if err := s.store.ArchiveSession(sid); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionArchived, map[string]any{
		"session_id": sid,
	})
	writeJSON(w, http.StatusOK, map[string]any{"archived": true, "session_id": sid})
}

func (s *Server) handleSessionEvents(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	afterSeq, _ := strconv.ParseInt(r.URL.Query().Get("after_seq"), 10, 64)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 {
		limit = 500
	} else if limit > 2000 {
		limit = 2000
	}
	s.hub.FlushSession(sid)
	evs, err := s.store.ListEventsAfter(sid, afterSeq, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if evs == nil {
		evs = []protocol.EventEnvelope{}
	}
	_, maxSeq, _, _ := s.store.EventBounds(sid)
	hasMore := len(evs) > 0 && evs[len(evs)-1].Seq < maxSeq
	writeJSON(w, http.StatusOK, map[string]any{
		"events":   evs,
		"head_seq": maxSeq,
		"has_more": hasMore,
	})
}

func (s *Server) handleStartTurnREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Text            string   `json:"text"`
		Prompt          string   `json:"prompt"`
		Images          []string `json:"images"`
		ModelRef        string   `json:"model_ref"`
		ModelID         string   `json:"model_id"`
		ReasoningEffort string   `json:"reasoning_effort"`
		ExecutionTier   string   `json:"execution_tier"`
		ApprovalPolicy  string   `json:"approval_policy"`
		ClientMsgID     string   `json:"client_msg_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	prompt := req.Prompt
	if prompt == "" {
		prompt = req.Text
	}
	modelRef := req.ModelRef
	if modelRef == "" {
		modelRef = req.ModelID
	}
	res, err := s.startTurnWithTier(r.Context(), sid, prompt, req.Images, modelRef, req.ReasoningEffort, req.ExecutionTier, req.ApprovalPolicy, req.ClientMsgID)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusAccepted, res)
}

func (s *Server) handleSteerREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		TurnID string `json:"turn_id"`
		Text   string `json:"text"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := s.steerSession(r.Context(), sid, req.TurnID, req.Text); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleInterruptREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	if err := s.interruptSession(r.Context(), sid); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleForkREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Title             string `json:"title"`
		CreateGitWorktree bool   `json:"create_git_worktree"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	forked, err := s.forkSession(r.Context(), sid, req.Title, req.CreateGitWorktree)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, forked)
}

func (s *Server) handleCompactSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	res, err := s.compactSession(r.Context(), sid)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleReviewSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Instructions string `json:"instructions"`
		BaseBranch   string `json:"base_branch"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}
	res, err := s.reviewSession(r.Context(), sid, req.Instructions, req.BaseBranch)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleKillSessionREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Level string `json:"level"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	lvl := sandbox.KillLevel(req.Level)
	if lvl == "" {
		lvl = sandbox.KillHard
	}
	if err := s.killSwitch.Trigger(r.Context(), lvl, sid); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "level": lvl})
}

func (s *Server) handleBudgetTopUp(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		DeltaUSD float64 `json:"delta_usd"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil || req.DeltaUSD <= 0 {
		writeError(w, http.StatusBadRequest, "positive delta_usd required")
		return
	}
	if s.tokens != nil {
		s.tokens.TopUpTurnUSD(sid, req.DeltaUSD)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "usage": s.tokens.UsageOf(sid)})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleApprovalRespondREST(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	aid := r.PathValue("aid")
	var req struct {
		SessionID string `json:"session_id"`
		Decision  string `json:"decision"`
		SteerText string `json:"steer_text"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := s.respondApproval(r.Context(), aid, req.SessionID, req.Decision, req.SteerText, dev.DeviceID); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleReadBlob(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	hash := r.PathValue("hash")
	data, err := s.store.ReadBlob(hash)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

// --- E2EE Vault Sync ---

func (s *Server) handleSyncStatus(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"summary":   s.vault.Summary(),
		"conflicts": s.vault.ListConflicts(),
		"providers": s.vault.ProviderInventory(),
	})
}

func (s *Server) openSyncEntities(w http.ResponseWriter, r *http.Request, dev *auth.Device) ([]vault.SyncEntity, error) {
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 16<<20))
	if err != nil {
		return nil, fmt.Errorf("read sync body: %w", err)
	}
	var env vault.EnvelopeV1
	if err := json.Unmarshal(raw, &env); err != nil {
		return nil, fmt.Errorf("invalid envelope json: %w", err)
	}
	if env.Ciphertext == "" || env.EphemeralPub == "" || env.Sig == "" {
		return nil, errors.New("e2ee envelope fields (ephemeral_pub, nonce, ciphertext, sig) are required")
	}
	if env.DeviceID != "" && env.DeviceID != dev.DeviceID {
		return nil, errors.New("envelope device_id mismatch")
	}

	nodeXPriv, err := s.cfg.X25519PrivateKey()
	if err != nil {
		return nil, fmt.Errorf("load node x25519 key: %w", err)
	}
	devEdPub, err := dev.Ed25519PublicKey()
	if err != nil {
		return nil, err
	}

	plaintext, err := vault.OpenEnvelope(env, nodeXPriv, devEdPub)
	if err != nil {
		return nil, fmt.Errorf("decrypt e2ee envelope: %w", err)
	}

	// Accept either {"entities":[...]} wrapper or bare [...] array.
	var wrapper struct {
		Entities []vault.SyncEntity `json:"entities"`
	}
	if err := json.Unmarshal(plaintext, &wrapper); err == nil && wrapper.Entities != nil {
		return wrapper.Entities, nil
	}
	var entities []vault.SyncEntity
	if err := json.Unmarshal(plaintext, &entities); err != nil {
		return nil, fmt.Errorf("decode decrypted sync entities: %w", err)
	}
	return entities, nil
}

func (s *Server) handleSyncSnapshot(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	entities, err := s.openSyncEntities(w, r, dev)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	for i := range entities {
		if strings.TrimSpace(entities[i].WriterDevice) == "" {
			entities[i].WriterDevice = dev.DeviceID
		}
	}
	if strings.EqualFold(strings.TrimSpace(r.URL.Query().Get("mode")), "replace") {
		rev, err := s.vault.ApplySnapshotReplace(entities)
		if err != nil {
			writeError(w, http.StatusInternalServerError, err.Error())
			return
		}
		s.materializeVaultSkills()
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":        true,
			"revision":  rev,
			"summary":   s.vault.Summary(),
			"conflicts": []vault.SyncConflict{},
		})
		return
	}
	rev, report, err := s.vault.ApplySnapshotWithReport(entities, dev.DeviceID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.materializeVaultSkills()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"revision":     rev,
		"summary":      s.vault.Summary(),
		"conflicts":    []vault.SyncConflict{},
		"merge_report": report,
	})
}

func (s *Server) handleSyncDelta(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	entities, err := s.openSyncEntities(w, r, dev)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	for i := range entities {
		if strings.TrimSpace(entities[i].WriterDevice) == "" {
			entities[i].WriterDevice = dev.DeviceID
		}
	}
	rev, conflicts, report, err := s.vault.ApplyDeltaWithReport(entities, dev.DeviceID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.materializeVaultSkills()
	if conflicts == nil {
		conflicts = []vault.SyncConflict{}
	}
	if len(conflicts) > 0 {
		_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSyncConflictDetected, map[string]any{
			"conflicts": conflicts,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"revision":     rev,
		"conflicts":    conflicts,
		"summary":      s.vault.Summary(),
		"merge_report": report,
	})
}

func (s *Server) handleSyncRevoke(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	var req struct {
		EntityIDs []string `json:"entity_ids"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := s.vault.RevokeEntities(req.EntityIDs); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	// Immediately revoke all active ephemeral session tokens so revoked keys can no longer be used.
	if s.tokens != nil {
		s.tokens.RevokeAll()
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "summary": s.vault.Summary()})
}

func (s *Server) handleListConflicts(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeJSON(w, http.StatusOK, map[string]any{"conflicts": []any{}})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"conflicts": s.vault.ListConflicts()})
}

func (s *Server) handleResolveConflict(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	var req struct {
		EntityID   string `json:"entity_id"`
		Resolution string `json:"resolution"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if req.EntityID == "" {
		req.EntityID = r.PathValue("entity_id")
	}
	if err := s.vault.ResolveConflict(req.EntityID, req.Resolution); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "summary": s.vault.Summary()})
}

func (s *Server) materializeVaultSkills() {
	if s.vault == nil || s.paths.SkillsDir == "" {
		return
	}
	for _, sk := range s.vault.ListSkills() {
		slug := sk.Slug
		if slug == "" {
			slug = sk.ID
		}
		if slug == "" || strings.ContainsAny(slug, `/\..`) {
			continue
		}
		dir := filepath.Join(s.paths.SkillsDir, "mewhub-"+slug)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			continue
		}
		md := fmt.Sprintf("# %s\n\n%s\n", sk.Title, sk.Content)
		_ = os.WriteFile(filepath.Join(dir, "SKILL.md"), []byte(md), 0o644)
	}
}

// --- Workspaces, Files, Git, Previews ---

func (s *Server) handleListWorkspaces(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	s.cfgMu.Lock()
	list := append([]config.WorkspaceConfig(nil), s.cfg.Workspaces...)
	s.cfgMu.Unlock()
	if list == nil {
		list = []config.WorkspaceConfig{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"workspaces": list})
}

type workspaceResponse struct {
	config.WorkspaceConfig
	IsGitRepo  bool   `json:"is_git_repo"`
	GitBranch  string `json:"git_branch,omitempty"`
	DirtyCount int    `json:"dirty_count"`
}

func cleanWorkspacePath(p string) (string, error) {
	p = strings.TrimSpace(p)
	if p == "" {
		return "", nil
	}
	p = filepath.Clean(p)
	if len(p) > 1 {
		if trimmed := strings.TrimRight(p, `/\`); trimmed != "" {
			p = trimmed
		} else {
			p = string(filepath.Separator)
		}
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", err
	}
	abs = filepath.Clean(abs)
	if len(abs) > 1 {
		if trimmed := strings.TrimRight(abs, `/\`); trimmed != "" {
			return trimmed, nil
		}
		return string(filepath.Separator), nil
	}
	return abs, nil
}

func enrichWorkspace(ctx context.Context, ws config.WorkspaceConfig) workspaceResponse {
	resp := workspaceResponse{WorkspaceConfig: ws}
	if fi, err := os.Stat(ws.Path); err == nil && fi.IsDir() {
		if st, err := workspace.GitStatus(ctx, ws.Path); err == nil && st != nil {
			resp.IsGitRepo = st.IsGitRepo
			resp.GitBranch = st.Branch
			resp.DirtyCount = len(st.Files)
		}
	}
	return resp
}

func (s *Server) handleAddWorkspace(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		ID              string `json:"id"`
		Name            string `json:"name"`
		Path            string `json:"path"`
		Mode            string `json:"mode"` // existing (default) | create | clone
		CreateIfMissing bool   `json:"create_if_missing"`
		RepoURL         string `json:"repo_url"`
		Branch          string `json:"branch"`
		GitInit         bool   `json:"git_init"`
		GitHubToken     string `json:"github_token"`
		DefaultEngine   string `json:"default_engine"`
		DefaultModel    string `json:"default_model"`
		ApprovalPolicy  string `json:"approval_policy"`
		SandboxNetwork  bool   `json:"sandbox_network"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if strings.TrimSpace(req.ID) == NoProjectWorkspaceID {
		writeError(w, http.StatusBadRequest, "workspace id _none is reserved")
		return
	}

	mode := strings.ToLower(strings.TrimSpace(req.Mode))
	if mode == "" {
		if req.GitInit || req.CreateIfMissing {
			mode = "create"
		} else {
			mode = "existing"
		}
	}

	rawPath := expandUserPath(req.Path)
	if mode == "clone" && rawPath == "" && strings.TrimSpace(req.RepoURL) != "" {
		if _, repo, err := workspace.ParseRepoSlugFromURL(req.RepoURL); err == nil && repo != "" {
			rawPath = expandUserPath(filepath.Join("~/projects", repo))
		}
	}
	if rawPath == "" {
		writeError(w, http.StatusBadRequest, "path is required")
		return
	}
	absPath, err := cleanWorkspacePath(rawPath)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	switch mode {
	case "existing":
		if fi, err := os.Stat(absPath); err != nil || !fi.IsDir() {
			writeError(w, http.StatusBadRequest, "workspace path must be an existing directory")
			return
		}
	case "create":
		if err := os.MkdirAll(absPath, 0o755); err != nil {
			writeError(w, http.StatusBadRequest, fmt.Sprintf("create workspace dir: %v", err))
			return
		}
		if req.GitInit {
			if err := workspace.GitInit(r.Context(), absPath); err != nil {
				writeError(w, http.StatusBadRequest, err.Error())
				return
			}
		}
	case "clone":
		if strings.TrimSpace(req.RepoURL) == "" {
			writeError(w, http.StatusBadRequest, "repo_url is required for clone mode")
			return
		}
		if _, err := os.Stat(absPath); err == nil {
			writeError(w, http.StatusConflict, "destination path already exists")
			return
		}
		ga := s.resolveGitAuth(req.GitHubToken)
		if err := workspace.GitClone(r.Context(), req.RepoURL, absPath, req.Branch, ga); err != nil {
			writeError(w, http.StatusBadGateway, s.scrubErrorText(err.Error(), req.GitHubToken))
			return
		}
	default:
		writeError(w, http.StatusBadRequest, fmt.Sprintf("unsupported workspace mode %q", req.Mode))
		return
	}

	ws := config.WorkspaceConfig{
		ID:             strings.TrimSpace(req.ID),
		Name:           strings.TrimSpace(req.Name),
		Path:           absPath,
		DefaultEngine:  strings.TrimSpace(req.DefaultEngine),
		DefaultModel:   strings.TrimSpace(req.DefaultModel),
		ApprovalPolicy: strings.TrimSpace(req.ApprovalPolicy),
		SandboxNetwork: req.SandboxNetwork,
	}
	if ws.ID == "" {
		ws.ID = "ws_" + uuid.NewString()[:8]
	}
	if ws.Name == "" {
		ws.Name = filepath.Base(absPath)
	}

	s.cfgMu.Lock()
	for _, existing := range s.cfg.Workspaces {
		if existing.ID == ws.ID {
			s.cfgMu.Unlock()
			writeError(w, http.StatusConflict, fmt.Sprintf("workspace %q already exists", ws.ID))
			return
		}
	}
	s.cfg.Workspaces = append(s.cfg.Workspaces, ws)
	if s.cfgPath != "" {
		_ = config.Save(s.cfgPath, s.cfg)
	}
	s.cfgMu.Unlock()

	writeJSON(w, http.StatusCreated, ws)
}

func (s *Server) handleUpdateWorkspace(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	wid := strings.TrimSpace(r.PathValue("wid"))
	if wid == NoProjectWorkspaceID {
		writeError(w, http.StatusBadRequest, "cannot modify reserved scratch workspace")
		return
	}

	var req struct {
		Name            *string `json:"name"`
		Path            *string `json:"path"`
		CreateIfMissing *bool   `json:"create_if_missing"`
		DefaultEngine   *string `json:"default_engine"`
		DefaultModel    *string `json:"default_model"`
		ApprovalPolicy  *string `json:"approval_policy"`
		SandboxNetwork  *bool   `json:"sandbox_network"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}

	s.cfgMu.Lock()
	idx := -1
	var current config.WorkspaceConfig
	for i, ws := range s.cfg.Workspaces {
		if ws.ID == wid {
			idx = i
			current = ws
			break
		}
	}
	if idx < 0 {
		s.cfgMu.Unlock()
		writeError(w, http.StatusNotFound, "workspace not found")
		return
	}
	s.cfgMu.Unlock()

	newPath := current.Path
	pathChanged := false
	if req.Path != nil {
		rawPath := expandUserPath(*req.Path)
		if rawPath == "" {
			writeError(w, http.StatusBadRequest, "path cannot be empty")
			return
		}
		absPath, err := cleanWorkspacePath(rawPath)
		if err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		if absPath != current.Path {
			s.cfgMu.Lock()
			for _, other := range s.cfg.Workspaces {
				if other.ID == wid {
					continue
				}
				otherPath := other.Path
				if cleaned, cErr := cleanWorkspacePath(expandUserPath(other.Path)); cErr == nil && cleaned != "" {
					otherPath = cleaned
				}
				if otherPath == absPath {
					s.cfgMu.Unlock()
					writeError(w, http.StatusConflict, fmt.Sprintf("workspace path %q is already registered", absPath))
					return
				}
			}
			s.cfgMu.Unlock()

			createIfMissing := req.CreateIfMissing != nil && *req.CreateIfMissing
			if createIfMissing {
				if err := os.MkdirAll(absPath, 0o755); err != nil {
					writeError(w, http.StatusBadRequest, fmt.Sprintf("create workspace dir: %v", err))
					return
				}
			} else {
				if fi, err := os.Stat(absPath); err != nil || !fi.IsDir() {
					writeError(w, http.StatusBadRequest, "workspace path must be an existing directory")
					return
				}
			}
			newPath = absPath
			pathChanged = true
		}
	}

	s.cfgMu.Lock()
	idx = -1
	for i, ws := range s.cfg.Workspaces {
		if ws.ID == wid {
			idx = i
			break
		}
	}
	if idx < 0 {
		s.cfgMu.Unlock()
		writeError(w, http.StatusNotFound, "workspace not found")
		return
	}
	if pathChanged {
		for _, other := range s.cfg.Workspaces {
			if other.ID == wid {
				continue
			}
			otherPath := other.Path
			if cleaned, cErr := cleanWorkspacePath(expandUserPath(other.Path)); cErr == nil && cleaned != "" {
				otherPath = cleaned
			}
			if otherPath == newPath {
				s.cfgMu.Unlock()
				writeError(w, http.StatusConflict, fmt.Sprintf("workspace path %q is already registered", newPath))
				return
			}
		}
	}

	prev := s.cfg.Workspaces[idx]
	updated := prev
	if pathChanged {
		updated.Path = newPath
	}
	if req.Name != nil {
		if n := strings.TrimSpace(*req.Name); n != "" {
			updated.Name = n
		}
	}
	if req.DefaultEngine != nil {
		updated.DefaultEngine = strings.TrimSpace(*req.DefaultEngine)
	}
	if req.DefaultModel != nil {
		updated.DefaultModel = strings.TrimSpace(*req.DefaultModel)
	}
	if req.ApprovalPolicy != nil {
		updated.ApprovalPolicy = strings.TrimSpace(*req.ApprovalPolicy)
	}
	if req.SandboxNetwork != nil {
		updated.SandboxNetwork = *req.SandboxNetwork
	}
	s.cfg.Workspaces[idx] = updated
	if s.cfgPath != "" {
		if err := config.Save(s.cfgPath, s.cfg); err != nil {
			s.cfg.Workspaces[idx] = prev
			s.cfgMu.Unlock()
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("save config: %v", err))
			return
		}
	}
	s.cfgMu.Unlock()

	if s.store != nil && (updated.Name != prev.Name || updated.Path != prev.Path) {
		if err := s.store.UpdateWorkspaceSessions(wid, updated.Name, updated.Path); err != nil {
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("update workspace sessions: %v", err))
			return
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{"workspace": enrichWorkspace(r.Context(), updated)})
}

func (s *Server) handleWorkspaceTree(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	depth, _ := strconv.Atoi(r.URL.Query().Get("depth"))
	entries, err := workspace.ListTree(ws.Path, rel, depth)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, workspace.ErrPathEscape) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"entries": entries})
}

func (s *Server) handleWorkspaceFileRead(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	start, end := int64(0), int64(-1)
	if rng := strings.TrimSpace(r.Header.Get("Range")); strings.HasPrefix(rng, "bytes=") {
		spec := strings.TrimPrefix(rng, "bytes=")
		parts := strings.SplitN(spec, "-", 2)
		if v, err := strconv.ParseInt(parts[0], 10, 64); err == nil {
			start = v
		}
		if len(parts) == 2 && parts[1] != "" {
			if v, err := strconv.ParseInt(parts[1], 10, 64); err == nil {
				end = v
			}
		}
	}

	res, err := workspace.ReadFileRange(ws.Path, rel, start, end)
	if err != nil {
		status := http.StatusNotFound
		if errors.Is(err, workspace.ErrPathEscape) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	w.Header().Set("ETag", `"`+res.ETag+`"`)
	writeJSON(w, http.StatusOK, map[string]any{
		"path":      res.Path,
		"content":   string(res.Data),
		"size":      res.Size,
		"start":     res.Start,
		"end":       res.End,
		"etag":      res.ETag,
		"mime_type": res.MimeType,
		"is_binary": res.IsBinary,
		"truncated": res.Truncated,
	})
}

func (s *Server) handleWorkspaceFileWrite(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	ifMatch := r.Header.Get("If-Match")
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 16<<20))
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	etag, err := workspace.WriteFileOptimistic(ws.Path, rel, data, ifMatch)
	if err != nil {
		switch {
		case errors.Is(err, workspace.ErrConflict):
			writeError(w, http.StatusPreconditionFailed, err.Error())
		case errors.Is(err, workspace.ErrPathEscape), errors.Is(err, workspace.ErrProtectedPath):
			writeError(w, http.StatusForbidden, err.Error())
		default:
			writeError(w, http.StatusBadRequest, err.Error())
		}
		return
	}
	w.Header().Set("ETag", `"`+etag+`"`)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "path": rel, "etag": etag})
}

func (s *Server) handleWorkspaceUpload(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	uploadID := r.Header.Get("X-Upload-Id")
	if uploadID == "" {
		uploadID = r.URL.Query().Get("upload_id")
	}
	offset, _ := strconv.ParseInt(r.Header.Get("X-Chunk-Offset"), 10, 64)
	final := r.Header.Get("X-Finalize") == "1" || r.URL.Query().Get("final") == "1"
	expectedSHA := r.Header.Get("X-Expected-SHA256")

	chunk, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 32<<20))
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	stagingDir := filepath.Join(s.paths.StagingDir, "uploads")
	res, err := workspace.UploadChunk(ws.Path, stagingDir, rel, uploadID, offset, chunk, final, expectedSHA)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, workspace.ErrPathEscape) || errors.Is(err, workspace.ErrProtectedPath) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleWorkspaceGitStatus(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	st, err := workspace.GitStatus(r.Context(), ws.Path)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleWorkspaceGitDiff(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	diffRes, err := workspace.GitDiff(r.Context(), ws.Path, r.URL.Query().Get("path"))
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	var changed []string
	for _, f := range diffRes.Files {
		changed = append(changed, f.Path)
	}
	br := sandbox.AnalyzeBlastRadius(diffRes.RawDiff, changed, "unknown")
	writeJSON(w, http.StatusOK, map[string]any{
		"files":           diffRes.Files,
		"raw_diff":        diffRes.RawDiff,
		"files_changed":   diffRes.FilesChanged,
		"total_additions": diffRes.TotalAdditions,
		"total_deletions": diffRes.TotalDeletions,
		"blast_radius":    br,
	})
}

func (s *Server) handleWorkspaceGitLog(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	commits, err := workspace.GitLog(r.Context(), ws.Path, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"commits": commits})
}

func (s *Server) handleWorkspaceCheckpoint(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		TurnID string `json:"turn_id"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	if req.TurnID == "" {
		req.TurnID = "cp_" + uuid.NewString()[:8]
	}
	cp, err := workspace.CreateShadowCheckpoint(r.Context(), ws.Path, req.TurnID)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, cp)
}

func (s *Server) handleWorkspaceRollback(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		CheckpointID string `json:"checkpoint_id"`
		TurnID       string `json:"turn_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	id := req.TurnID
	if id == "" {
		id = req.CheckpointID
	}
	if err := workspace.RollbackShadowCheckpoint(r.Context(), ws.Path, id); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "turn_id": id})
}

func (s *Server) handleWorkspaceRevertHunk(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Path      string `json:"path"`
		HunkIndex int    `json:"hunk_index"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := workspace.RevertHunk(r.Context(), ws.Path, req.Path, req.HunkIndex); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleListPreviews(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	wid := r.PathValue("wid")
	writeJSON(w, http.StatusOK, map[string]any{"previews": s.previews.List(wid)})
}

func (s *Server) handleRegisterPreview(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	wid := r.PathValue("wid")
	if _, err := s.resolveWorkspace(wid); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Port          int    `json:"port"`
		FrameworkHint string `json:"framework_hint"`
		SessionID     string `json:"session_id"`
		TTLSeconds    int    `json:"ttl_seconds"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	ttl := time.Duration(req.TTLSeconds) * time.Second
	entry, err := s.previews.Register(wid, req.Port, req.FrameworkHint, ttl)
	if err != nil {
		writeError(w, http.StatusForbidden, err.Error())
		return
	}
	targetSession := req.SessionID
	if targetSession == "" {
		targetSession = protocol.NodeSessionID
	}
	_, _ = s.hub.Publish(targetSession, "", "", protocol.EventPreviewPortDetected, map[string]any{
		"preview_id":     entry.ID,
		"port":           entry.Port,
		"framework_hint": entry.FrameworkHint,
		"preview_url":    entry.PreviewPath,
	})
	writeJSON(w, http.StatusCreated, entry)
}

func (s *Server) handleDeletePreview(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	pid := r.PathValue("pid")
	if !s.previews.Unregister(pid) {
		writeError(w, http.StatusNotFound, "preview not found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "preview_id": pid})
}

// --- Notifications ---

func (s *Server) handleGetNotifyConfig(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	hooks := s.notifier.Webhooks()
	// Mask tokens in GET responses.
	masked := make([]config.WebhookConfig, len(hooks))
	for i, h := range hooks {
		if h.Token != "" {
			h.Token = "***"
		}
		masked[i] = h
	}
	writeJSON(w, http.StatusOK, map[string]any{"webhooks": masked})
}

func (s *Server) handlePutNotifyConfig(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Webhooks []config.WebhookConfig `json:"webhooks"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	s.notifier.SetWebhooks(req.Webhooks)
	s.cfg.Webhooks = req.Webhooks
	if s.cfgPath != "" {
		_ = config.Save(s.cfgPath, s.cfg)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "count": len(req.Webhooks)})
}

func (s *Server) handleNotifyTest(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Webhook *config.WebhookConfig `json:"webhook"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)

	msg := notify.Notification{
		Event: "test",
		Title: fmt.Sprintf("[%s] MewHub Notification Test", s.cfg.NodeName),
		Body:  "Remote work mode notifications are configured and working.",
	}
	if req.Webhook != nil {
		res := s.notifier.SendOne(r.Context(), *req.Webhook, msg)
		writeJSON(w, http.StatusOK, map[string]any{"ok": res.OK, "result": res})
		return
	}
	results := s.notifier.SendAll(r.Context(), msg)
	allOK := len(results) > 0
	for _, res := range results {
		if !res.OK {
			allOK = false
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": allOK, "results": results})
}

// --- Admin, WorkPack Updates, Drain, Wipe, Kill Switch ---

func (s *Server) fallbackUpdatePolicy() updater.UpdatePolicy {
	s.cfgMu.Lock()
	defer s.cfgMu.Unlock()
	return updater.UpdatePolicy{
		AutoCheckEnabled:   s.cfg.AutoUpdateCheck,
		AutoApplyEnabled:   s.cfg.AutoUpdateApply,
		CheckIntervalHours: config.ClampUpdateIntervalHours(s.cfg.AutoUpdateIntervalHours),
		Channel:            s.cfg.UpdateChannel,
		MirrorPrefix:       s.cfg.MirrorPrefix,
	}
}

func (s *Server) handlePackStatus(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.updater == nil {
		policy := s.fallbackUpdatePolicy()
		writeJSON(w, http.StatusOK, map[string]any{
			"current_version":  s.packVersion,
			"codex_version":    s.codexVersion,
			"channel":          policy.Channel,
			"protocol_version": protocol.ProtocolVersion,
			"state":            "confirmed",
			"update_available": false,
			"policy":           policy,
		})
		return
	}
	if r.URL.Query().Get("check") == "1" {
		mirror := r.URL.Query().Get("mirror")
		if mirror == "" {
			s.cfgMu.Lock()
			mirror = s.cfg.MirrorPrefix
			s.cfgMu.Unlock()
		}
		_, _ = s.updater.CheckUpdateWithOptions(r.Context(), mirror, false)
	}
	writeJSON(w, http.StatusOK, s.updater.Status())
}

func (s *Server) handleGetUpdatePolicy(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	if s.updater == nil {
		policy := s.fallbackUpdatePolicy()
		writeJSON(w, http.StatusOK, map[string]any{
			"policy": policy,
			"pack_status": updater.PackStatus{
				CurrentVersion:  s.packVersion,
				CodexVersion:    s.codexVersion,
				Channel:         policy.Channel,
				ProtocolVersion: protocol.ProtocolVersion,
				State:           "confirmed",
				Policy:          policy,
			},
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"policy":      s.updater.Policy(),
		"pack_status": s.updater.Status(),
	})
}

func (s *Server) handlePutUpdatePolicy(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		AutoCheckEnabled   *bool   `json:"auto_check_enabled"`
		AutoApplyEnabled   *bool   `json:"auto_apply_enabled"`
		CheckIntervalHours *int    `json:"check_interval_hours"`
		Channel            *string `json:"channel"`
		MirrorPrefix       *string `json:"mirror_prefix"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}

	if req.Channel != nil {
		ch := strings.ToLower(strings.TrimSpace(*req.Channel))
		if ch == "" {
			ch = config.DefaultUpdateChannel
		}
		if ch != "stable" && ch != "beta" {
			writeError(w, http.StatusBadRequest, "channel must be stable or beta")
			return
		}
		req.Channel = &ch
	}

	s.cfgMu.Lock()
	policy := updater.UpdatePolicy{
		AutoCheckEnabled:   s.cfg.AutoUpdateCheck,
		AutoApplyEnabled:   s.cfg.AutoUpdateApply,
		CheckIntervalHours: config.ClampUpdateIntervalHours(s.cfg.AutoUpdateIntervalHours),
		Channel:            s.cfg.UpdateChannel,
		MirrorPrefix:       s.cfg.MirrorPrefix,
	}
	if req.AutoCheckEnabled != nil {
		policy.AutoCheckEnabled = *req.AutoCheckEnabled
	}
	if req.AutoApplyEnabled != nil {
		policy.AutoApplyEnabled = *req.AutoApplyEnabled
	}
	if req.CheckIntervalHours != nil {
		policy.CheckIntervalHours = config.ClampUpdateIntervalHours(*req.CheckIntervalHours)
	}
	if req.Channel != nil {
		policy.Channel = *req.Channel
	}
	if req.MirrorPrefix != nil {
		policy.MirrorPrefix = strings.TrimSpace(*req.MirrorPrefix)
	}

	s.cfg.AutoUpdateCheck = policy.AutoCheckEnabled
	s.cfg.AutoUpdateApply = policy.AutoApplyEnabled
	s.cfg.AutoUpdateIntervalHours = policy.CheckIntervalHours
	s.cfg.UpdateChannel = policy.Channel
	s.cfg.MirrorPrefix = policy.MirrorPrefix
	if s.cfgPath != "" {
		if err := config.Save(s.cfgPath, s.cfg); err != nil {
			s.cfgMu.Unlock()
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("save config: %v", err))
			return
		}
	}
	s.cfgMu.Unlock()

	var packStatus updater.PackStatus
	if s.updater != nil {
		policy = s.updater.SetPolicy(policy)
		packStatus = s.updater.Status()
	} else {
		packStatus = updater.PackStatus{
			CurrentVersion:  s.packVersion,
			CodexVersion:    s.codexVersion,
			Channel:         policy.Channel,
			ProtocolVersion: protocol.ProtocolVersion,
			State:           "confirmed",
			Policy:          policy,
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"policy":      policy,
		"pack_status": packStatus,
	})
}

func (s *Server) handleAdminUpgradeCheck(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.updater == nil {
		writeError(w, http.StatusServiceUnavailable, "updater not initialized")
		return
	}
	var req struct {
		Force  bool   `json:"force"`
		Mirror string `json:"mirror"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}
	mirror := strings.TrimSpace(req.Mirror)
	if mirror == "" {
		s.cfgMu.Lock()
		mirror = s.cfg.MirrorPrefix
		s.cfgMu.Unlock()
	}

	_, err := s.updater.CheckUpdateWithOptions(r.Context(), mirror, req.Force)
	st := s.updater.Status()
	if err != nil {
		if errors.Is(err, updater.ErrRateLimited) ||
			st.LastCheckStatus == "rate_limited" ||
			st.LastCheckStatus == "cached" ||
			st.LastCheckStatus == "not_modified" {
			writeJSON(w, http.StatusOK, st)
			return
		}
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error":       err.Error(),
			"pack_status": st,
		})
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleAdminUpgrade(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.updater == nil {
		writeError(w, http.StatusServiceUnavailable, "updater not initialized")
		return
	}
	if s.updater.IsUpgrading() {
		writeJSON(w, http.StatusConflict, map[string]any{
			"error":       updater.ErrUpgradeInProgress.Error(),
			"pack_status": s.updater.Status(),
		})
		return
	}
	var req struct {
		Channel       string `json:"channel"`
		Mirror        string `json:"mirror"`
		Force         bool   `json:"force"`
		TargetVersion string `json:"target_version"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}
	mirror := strings.TrimSpace(req.Mirror)
	if mirror == "" {
		s.cfgMu.Lock()
		mirror = s.cfg.MirrorPrefix
		s.cfgMu.Unlock()
	}

	var manifest *updater.PackManifest
	var err error
	targetVersion := strings.TrimSpace(req.TargetVersion)
	if targetVersion != "" {
		manifest, err = s.updater.CheckUpdateForVersion(r.Context(), targetVersion, mirror)
		if errors.Is(err, updater.ErrInvalidTargetVersion) {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
	} else {
		manifest, err = s.updater.CheckUpdateWithOptions(r.Context(), mirror, true)
	}
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error":       err.Error(),
			"pack_status": s.updater.Status(),
		})
		return
	}
	if err := s.updater.ApplyFromManifest(r.Context(), *manifest, "", mirror); err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, updater.ErrUpgradeInProgress) {
			status = http.StatusConflict
		}
		writeJSON(w, status, map[string]any{
			"error":       err.Error(),
			"pack_status": s.updater.Status(),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"restarting":  true,
		"pack_status": s.updater.Status(),
	})
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	s.updater.RequestRestart("admin_upgrade")
}

func (s *Server) handleAdminUpgradeUpload(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.updater == nil {
		writeError(w, http.StatusServiceUnavailable, "updater not initialized")
		return
	}
	s.updater.HandleChunkUpload(w, r)
}

func (s *Server) handleAdminRollback(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	if s.updater == nil {
		writeError(w, http.StatusServiceUnavailable, "updater not initialized")
		return
	}
	restored, err := s.updater.Rollback()
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventPackRolledBack, map[string]any{
		"restored_version": restored,
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":               true,
		"restarting":       true,
		"restored_version": restored,
		"pack_status":      s.updater.Status(),
	})
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	s.updater.RequestRestart("admin_rollback")
}

func (s *Server) handleAdminDrain(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ctx, cancel := context.WithTimeout(r.Context(), 60*time.Second)
	defer cancel()
	if err := s.Drain(ctx); err != nil {
		writeError(w, http.StatusGatewayTimeout, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "draining": true})
}

func (s *Server) handleAdminWipe(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Scope string `json:"scope"` // secrets_only | all_work_data
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	if req.Scope == "" {
		req.Scope = "secrets_only"
	}

	// Panic kill all running sessions & revoke all ephemeral tokens first.
	_ = s.killSwitch.Trigger(r.Context(), sandbox.KillPanic, "")

	var receipt vault.WipeReceipt
	if s.vault != nil {
		signer, err := s.cfg.Ed25519PrivateKey()
		if err != nil {
			writeError(w, http.StatusInternalServerError, err.Error())
			return
		}
		rec, err := s.vault.Wipe(signer)
		if err != nil {
			writeError(w, http.StatusInternalServerError, err.Error())
			return
		}
		receipt = rec
	}

	if req.Scope == "all_work_data" {
		if s.paths.RuntimesDir != "" {
			_ = os.RemoveAll(s.paths.RuntimesDir)
			_ = os.MkdirAll(s.paths.RuntimesDir, 0o755)
		}
		if s.paths.BlobsDir != "" {
			_ = os.RemoveAll(s.paths.BlobsDir)
			_ = os.MkdirAll(s.paths.BlobsDir, 0o755)
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"scope":   req.Scope,
		"receipt": receipt,
	})
}

func (s *Server) handleAdminKillSwitch(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Level     string `json:"level"`
		SessionID string `json:"session_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	lvl := sandbox.KillLevel(strings.ToLower(strings.TrimSpace(req.Level)))
	if lvl == "" {
		lvl = sandbox.KillPanic
	}
	if err := s.killSwitch.Trigger(r.Context(), lvl, req.SessionID); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "level": lvl})
}
