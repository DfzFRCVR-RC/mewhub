package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/protocol"
)

func isActiveAgentStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "queued", "running", "pending":
		return true
	default:
		return false
	}
}

func (s *Server) upsertAgent(rec protocol.AgentRecord, eventType string) protocol.AgentRecord {
	now := time.Now().UnixMilli()
	if rec.StartedAt == 0 {
		rec.StartedAt = now
	}
	rec.UpdatedAt = now
	if !isActiveAgentStatus(rec.Status) && rec.CompletedAt == 0 {
		rec.CompletedAt = now
	}

	s.agentsMu.Lock()
	if s.agents[rec.SessionID] == nil {
		s.agents[rec.SessionID] = make(map[string]*protocol.AgentRecord)
	}
	cp := rec
	s.agents[rec.SessionID][rec.AgentID] = &cp
	activeCount := 0
	for _, a := range s.agents[rec.SessionID] {
		if isActiveAgentStatus(a.Status) {
			activeCount++
		}
	}
	s.agentsMu.Unlock()

	if s.store != nil {
		_ = s.store.UpdateSessionActiveAgents(rec.SessionID, activeCount)
	}
	if eventType != "" && s.hub != nil {
		_, _ = s.hub.Publish(rec.SessionID, rec.TurnID, rec.AgentID, eventType, rec)
	}
	s.publishSessionUpdated(rec.SessionID)
	return rec
}

func (s *Server) trackAgentEventFromEngine(sessionID, turnID, itemID, evType string, payload map[string]any) {
	if payload == nil {
		return
	}
	str := func(keys ...string) string {
		for _, k := range keys {
			if v, ok := payload[k].(string); ok && v != "" {
				return v
			}
		}
		return ""
	}
	agentID := str("agent_id")
	if agentID == "" {
		agentID = itemID
	}
	if agentID == "" {
		return
	}
	now := time.Now().UnixMilli()
	s.agentsMu.Lock()
	if s.agents[sessionID] == nil {
		s.agents[sessionID] = make(map[string]*protocol.AgentRecord)
	}
	existing := s.agents[sessionID][agentID]
	var rec protocol.AgentRecord
	if existing != nil {
		rec = *existing
	} else {
		rec = protocol.AgentRecord{
			AgentID:       agentID,
			SessionID:     sessionID,
			ParentAgentID: "agent_main",
			Name:          "Sub-Agent",
			Role:          "helper",
			StartedAt:     now,
		}
	}
	if turnID != "" {
		rec.TurnID = turnID
	}
	if v := str("parent_agent_id"); v != "" {
		rec.ParentAgentID = v
	}
	if v := str("name"); v != "" {
		rec.Name = v
	}
	if v := str("role"); v != "" {
		rec.Role = v
	}
	if v := str("status"); v != "" {
		rec.Status = v
	} else {
		switch evType {
		case protocol.EventAgentSpawned:
			rec.Status = "running"
		case protocol.EventAgentCompleted:
			rec.Status = "completed"
		case protocol.EventAgentFailed:
			rec.Status = "failed"
		}
	}
	if v := str("task_summary"); v != "" {
		rec.TaskSummary = v
	}
	if v := str("current_action"); v != "" {
		rec.CurrentAction = v
	}
	if v := str("output_preview"); v != "" {
		rec.OutputPreview = v
	}
	if v := str("model_ref"); v != "" {
		rec.ModelRef = v
	}
	if v := str("reasoning_effort"); v != "" {
		rec.ReasoningEffort = v
	}
	rec.UpdatedAt = now
	if !isActiveAgentStatus(rec.Status) && rec.CompletedAt == 0 {
		rec.CompletedAt = now
	}
	cp := rec
	s.agents[sessionID][agentID] = &cp
	activeCount := 0
	for _, a := range s.agents[sessionID] {
		if isActiveAgentStatus(a.Status) {
			activeCount++
		}
	}
	s.agentsMu.Unlock()

	if s.store != nil {
		_ = s.store.UpdateSessionActiveAgents(sessionID, activeCount)
	}
}

func (s *Server) listSessionAgents(sessionID string) (agents []protocol.AgentRecord, active, total int) {
	s.agentsMu.Lock()
	m := s.agents[sessionID]
	agents = make([]protocol.AgentRecord, 0, len(m))
	for _, a := range m {
		agents = append(agents, *a)
		if isActiveAgentStatus(a.Status) {
			active++
		}
	}
	s.agentsMu.Unlock()

	sort.Slice(agents, func(i, j int) bool {
		if agents[i].StartedAt != agents[j].StartedAt {
			return agents[i].StartedAt < agents[j].StartedAt
		}
		return agents[i].AgentID < agents[j].AgentID
	})
	return agents, active, len(agents)
}

func (s *Server) listAllAgents() []protocol.AgentRecord {
	s.agentsMu.Lock()
	var out []protocol.AgentRecord
	for _, m := range s.agents {
		for _, a := range m {
			out = append(out, *a)
		}
	}
	s.agentsMu.Unlock()
	if out == nil {
		out = []protocol.AgentRecord{}
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].UpdatedAt > out[j].UpdatedAt
	})
	return out
}

func (s *Server) getAgent(sessionID, agentID string) (protocol.AgentRecord, bool) {
	s.agentsMu.Lock()
	defer s.agentsMu.Unlock()
	if m := s.agents[sessionID]; m != nil {
		if a, ok := m[agentID]; ok {
			return *a, true
		}
	}
	return protocol.AgentRecord{}, false
}

func (s *Server) cancelKey(sessionID, agentID string) string {
	return sessionID + "\x00" + agentID
}

func (s *Server) startUltraAgents(ctx context.Context, sess *protocol.Session, turnID, prompt, workPath, modelRef, effort string) (string, engine.WorkspaceScan) {
	now := time.Now().UnixMilli()
	s.upsertAgent(protocol.AgentRecord{
		AgentID:         "coordinator",
		SessionID:       sess.SessionID,
		TurnID:          turnID,
		Name:            "Coordinator",
		Role:            "coordinator",
		Status:          "running",
		ModelRef:        modelRef,
		ReasoningEffort: effort,
		TaskSummary:     autoTitleFromPrompt(prompt),
		CurrentAction:   "Orchestrating parallel sub-agents",
		StartedAt:       now,
	}, protocol.EventAgentSpawned)

	// Run researcher scan concurrently with bounded wait so planner & coder receive live context quickly.
	s.upsertAgent(protocol.AgentRecord{
		AgentID:         "researcher",
		SessionID:       sess.SessionID,
		TurnID:          turnID,
		ParentAgentID:   "coordinator",
		Name:            "Researcher",
		Role:            "researcher",
		Status:          "running",
		ModelRef:        modelRef,
		ReasoningEffort: effort,
		TaskSummary:     "Scan workspace structure and git state",
		CurrentAction:   "Scanning repository files",
		StartedAt:       now,
	}, protocol.EventAgentSpawned)

	type scanResult struct {
		scan      engine.WorkspaceScan
		cancelled bool
	}
	scanCh := make(chan scanResult, 1)
	rCtx, rCancel := context.WithTimeout(ctx, 2*time.Second)
	rCancelKey := s.cancelKey(sess.SessionID, "researcher")
	s.agentsMu.Lock()
	s.agentCancels[rCancelKey] = rCancel
	s.agentsMu.Unlock()
	go func() {
		defer rCancel()
		defer func() {
			s.agentsMu.Lock()
			delete(s.agentCancels, rCancelKey)
			s.agentsMu.Unlock()
		}()
		scan := engine.ScanWorkspace(rCtx, workPath)
		scanCh <- scanResult{scan: scan, cancelled: rCtx.Err() != nil}
	}()

	var scan engine.WorkspaceScan
	select {
	case res := <-scanCh:
		scan = res.scan
		if res.cancelled {
			s.upsertAgent(protocol.AgentRecord{
				AgentID:         "researcher",
				SessionID:       sess.SessionID,
				TurnID:          turnID,
				ParentAgentID:   "coordinator",
				Name:            "Researcher",
				Role:            "researcher",
				Status:          "cancelled",
				ModelRef:        modelRef,
				ReasoningEffort: effort,
				TaskSummary:     "Scan workspace structure and git state",
				CurrentAction:   "Workspace scan cancelled",
				StartedAt:       now,
			}, protocol.EventAgentFailed)
		} else {
			s.upsertAgent(protocol.AgentRecord{
				AgentID:         "researcher",
				SessionID:       sess.SessionID,
				TurnID:          turnID,
				ParentAgentID:   "coordinator",
				Name:            "Researcher",
				Role:            "researcher",
				Status:          "completed",
				ModelRef:        modelRef,
				ReasoningEffort: effort,
				TaskSummary:     "Scan workspace structure and git state",
				CurrentAction:   "Workspace scan completed",
				OutputPreview:   scan.Summary,
				StartedAt:       now,
			}, protocol.EventAgentCompleted)
		}
	case <-time.After(350 * time.Millisecond):
		scan = engine.WorkspaceScan{Root: workPath, Summary: "Workspace scan running in background"}
		s.upsertAgent(protocol.AgentRecord{
			AgentID:         "researcher",
			SessionID:       sess.SessionID,
			TurnID:          turnID,
			ParentAgentID:   "coordinator",
			Name:            "Researcher",
			Role:            "researcher",
			Status:          "running",
			ModelRef:        modelRef,
			ReasoningEffort: effort,
			TaskSummary:     "Scan workspace structure and git state",
			CurrentAction:   "Finalizing background scan",
			StartedAt:       now,
		}, protocol.EventAgentUpdated)
		go func() {
			res := <-scanCh
			if res.cancelled {
				s.upsertAgent(protocol.AgentRecord{
					AgentID:         "researcher",
					SessionID:       sess.SessionID,
					TurnID:          turnID,
					ParentAgentID:   "coordinator",
					Name:            "Researcher",
					Role:            "researcher",
					Status:          "cancelled",
					ModelRef:        modelRef,
					ReasoningEffort: effort,
					TaskSummary:     "Scan workspace structure and git state",
					CurrentAction:   "Workspace scan cancelled",
					StartedAt:       now,
				}, protocol.EventAgentFailed)
				return
			}
			s.upsertAgent(protocol.AgentRecord{
				AgentID:         "researcher",
				SessionID:       sess.SessionID,
				TurnID:          turnID,
				ParentAgentID:   "coordinator",
				Name:            "Researcher",
				Role:            "researcher",
				Status:          "completed",
				ModelRef:        modelRef,
				ReasoningEffort: effort,
				TaskSummary:     "Scan workspace structure and git state",
				CurrentAction:   "Workspace scan completed",
				OutputPreview:   res.scan.Summary,
				StartedAt:       now,
			}, protocol.EventAgentCompleted)
		}()
	}

	s.upsertAgent(protocol.AgentRecord{
		AgentID:         "planner",
		SessionID:       sess.SessionID,
		TurnID:          turnID,
		ParentAgentID:   "coordinator",
		Name:            "Planner",
		Role:            "planner",
		Status:          "running",
		ModelRef:        modelRef,
		ReasoningEffort: effort,
		TaskSummary:     "Draft structured execution plan",
		CurrentAction:   "Synthesizing plan from scan",
		StartedAt:       now,
	}, protocol.EventAgentSpawned)

	plan := engine.BuildUltraPlan(prompt, scan)
	s.upsertAgent(protocol.AgentRecord{
		AgentID:         "planner",
		SessionID:       sess.SessionID,
		TurnID:          turnID,
		ParentAgentID:   "coordinator",
		Name:            "Planner",
		Role:            "planner",
		Status:          "completed",
		ModelRef:        modelRef,
		ReasoningEffort: effort,
		TaskSummary:     "Draft structured execution plan",
		CurrentAction:   "Plan ready",
		OutputPreview:   plan,
		StartedAt:       now,
	}, protocol.EventAgentCompleted)

	s.upsertAgent(protocol.AgentRecord{
		AgentID:         "coder",
		SessionID:       sess.SessionID,
		TurnID:          turnID,
		ParentAgentID:   "coordinator",
		Name:            "Coder",
		Role:            "coder",
		Status:          "running",
		ModelRef:        modelRef,
		ReasoningEffort: effort,
		TaskSummary:     autoTitleFromPrompt(prompt),
		CurrentAction:   "Executing primary worker turn",
		StartedAt:       now,
	}, protocol.EventAgentSpawned)

	s.upsertAgent(protocol.AgentRecord{
		AgentID:         "verifier",
		SessionID:       sess.SessionID,
		TurnID:          turnID,
		ParentAgentID:   "coordinator",
		Name:            "Verifier",
		Role:            "verifier",
		Status:          "queued",
		ModelRef:        modelRef,
		ReasoningEffort: effort,
		TaskSummary:     "Inspect git diff and status on turn completion",
		CurrentAction:   "Waiting for coder turn completion",
		StartedAt:       now,
	}, protocol.EventAgentSpawned)

	return engine.BuildCoderContext(prompt, scan, plan), scan
}

func (s *Server) finishTurnAgents(sessionID, turnID string, succeeded bool, errMsg string) {
	sess, _ := s.store.GetSession(sessionID)
	isUltra := sess != nil && engine.NormalizeExecutionTier(sess.ExecutionTier) == "ultra"

	if !isUltra {
		if existing, ok := s.getAgent(sessionID, "agent_main"); ok {
			if succeeded {
				existing.Status = "completed"
				existing.CurrentAction = "Turn completed"
				s.upsertAgent(existing, protocol.EventAgentCompleted)
			} else {
				existing.Status = "failed"
				existing.CurrentAction = firstNonEmpty(errMsg, "Turn failed")
				s.upsertAgent(existing, protocol.EventAgentFailed)
			}
		}
		return
	}

	if coder, ok := s.getAgent(sessionID, "coder"); ok {
		if succeeded {
			coder.Status = "completed"
			coder.CurrentAction = "Code turn completed"
			s.upsertAgent(coder, protocol.EventAgentCompleted)
		} else {
			coder.Status = "failed"
			coder.CurrentAction = firstNonEmpty(errMsg, "Code turn failed")
			s.upsertAgent(coder, protocol.EventAgentFailed)
		}
	}

	if !succeeded {
		if ver, ok := s.getAgent(sessionID, "verifier"); ok && isActiveAgentStatus(ver.Status) {
			ver.Status = "cancelled"
			ver.CurrentAction = "Skipped due to turn failure"
			s.upsertAgent(ver, protocol.EventAgentFailed)
		}
		if coord, ok := s.getAgent(sessionID, "coordinator"); ok {
			coord.Status = "failed"
			coord.CurrentAction = firstNonEmpty(errMsg, "Orchestration stopped")
			s.upsertAgent(coord, protocol.EventAgentFailed)
		}
		return
	}

	// Run verifier asynchronously on successful Ultra turn completion.
	var workPath string
	if sess != nil {
		if ws, err := s.resolveWorkspace(sess.WorkspaceID); err == nil {
			workPath = ws.Path
			if sess.WorktreePath != "" {
				workPath = sess.WorktreePath
			}
		}
	}
	vCtx, vCancel := context.WithTimeout(context.Background(), 5*time.Second)
	s.agentsMu.Lock()
	s.agentCancels[s.cancelKey(sessionID, "verifier")] = vCancel
	s.agentsMu.Unlock()

	if ver, ok := s.getAgent(sessionID, "verifier"); ok {
		ver.Status = "running"
		ver.TurnID = turnID
		ver.CurrentAction = "Checking git status and diff"
		s.upsertAgent(ver, protocol.EventAgentUpdated)
	}
	go func() {
		defer vCancel()
		defer func() {
			s.agentsMu.Lock()
			delete(s.agentCancels, s.cancelKey(sessionID, "verifier"))
			s.agentsMu.Unlock()
		}()
		report := engine.VerifyWorkspaceChanges(vCtx, workPath)
		cancelled := vCtx.Err() != nil
		if ver, ok := s.getAgent(sessionID, "verifier"); ok {
			if cancelled {
				ver.Status = "cancelled"
				ver.CurrentAction = "Verification cancelled"
				s.upsertAgent(ver, protocol.EventAgentFailed)
			} else {
				ver.Status = "completed"
				ver.CurrentAction = "Verification finished"
				ver.OutputPreview = report.Summary
				s.upsertAgent(ver, protocol.EventAgentCompleted)
			}
		}
		if coord, ok := s.getAgent(sessionID, "coordinator"); ok {
			if cancelled {
				coord.Status = "cancelled"
				coord.CurrentAction = "Verification cancelled"
				s.upsertAgent(coord, protocol.EventAgentFailed)
			} else {
				coord.Status = "completed"
				coord.CurrentAction = "All Ultra sub-agents finished"
				coord.OutputPreview = report.Summary
				s.upsertAgent(coord, protocol.EventAgentCompleted)
			}
		}
	}()
}

func (s *Server) spawnHelperAgent(sessionID, name, role, prompt, modelRef, reasoningEffort string) (protocol.AgentRecord, error) {
	sess, err := s.store.GetSession(sessionID)
	if err != nil {
		return protocol.AgentRecord{}, err
	}
	if strings.TrimSpace(prompt) == "" {
		return protocol.AgentRecord{}, errors.New("prompt is required")
	}
	role = strings.ToLower(strings.TrimSpace(role))
	if role == "" {
		role = "helper"
	}
	name = strings.TrimSpace(name)
	if name == "" {
		runes := []rune(role)
		name = strings.ToUpper(string(runes[0])) + string(runes[1:])
	}
	parent := "agent_main"
	if engine.NormalizeExecutionTier(sess.ExecutionTier) == "ultra" {
		parent = "coordinator"
	}
	if strings.TrimSpace(modelRef) == "" {
		modelRef = sess.ModelRef
	}
	if strings.TrimSpace(reasoningEffort) == "" {
		reasoningEffort = sess.ReasoningEffort
	}

	aid := "agent_sub_" + uuid.NewString()[:8]
	rec := protocol.AgentRecord{
		AgentID:         aid,
		SessionID:       sessionID,
		ParentAgentID:   parent,
		Name:            name,
		Role:            role,
		Status:          "running",
		ModelRef:        modelRef,
		ReasoningEffort: reasoningEffort,
		TaskSummary:     autoTitleFromPrompt(prompt),
		CurrentAction:   "Starting helper task",
		StartedAt:       time.Now().UnixMilli(),
	}
	rec = s.upsertAgent(rec, protocol.EventAgentSpawned)

	var workPath string
	if ws, wsErr := s.resolveWorkspace(sess.WorkspaceID); wsErr == nil {
		workPath = ws.Path
		if sess.WorktreePath != "" {
			workPath = sess.WorktreePath
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	s.agentsMu.Lock()
	s.agentCancels[s.cancelKey(sessionID, aid)] = cancel
	s.agentsMu.Unlock()

	go func() {
		defer cancel()
		defer func() {
			s.agentsMu.Lock()
			delete(s.agentCancels, s.cancelKey(sessionID, aid))
			s.agentsMu.Unlock()
		}()
		var out string
		switch role {
		case "researcher":
			scan := engine.ScanWorkspace(ctx, workPath)
			out = scan.Summary
		case "planner":
			scan := engine.ScanWorkspace(ctx, workPath)
			out = engine.BuildUltraPlan(prompt, scan)
		case "verifier":
			v := engine.VerifyWorkspaceChanges(ctx, workPath)
			out = v.Summary
		default:
			scan := engine.ScanWorkspace(ctx, workPath)
			out = fmt.Sprintf("Helper [%s] scoped task: %s (%s)", role, autoTitleFromPrompt(prompt), scan.Summary)
		}
		if ctx.Err() != nil {
			rec.Status = "cancelled"
			rec.CurrentAction = "Cancelled by user"
			s.upsertAgent(rec, protocol.EventAgentFailed)
			return
		}
		rec.OutputPreview = out
		rec.CurrentAction = "Output ready"
		s.upsertAgent(rec, protocol.EventAgentOutput)

		rec.Status = "completed"
		rec.CurrentAction = "Completed"
		s.upsertAgent(rec, protocol.EventAgentCompleted)
	}()

	return rec, nil
}

func (s *Server) cancelAgent(sessionID, agentID string) (protocol.AgentRecord, error) {
	key := s.cancelKey(sessionID, agentID)
	s.agentsMu.Lock()
	cancel := s.agentCancels[key]
	delete(s.agentCancels, key)
	s.agentsMu.Unlock()
	if cancel != nil {
		cancel()
	}
	rec, ok := s.getAgent(sessionID, agentID)
	if !ok {
		return protocol.AgentRecord{}, fmt.Errorf("agent %q not found in session %q", agentID, sessionID)
	}
	if isActiveAgentStatus(rec.Status) {
		rec.Status = "cancelled"
		rec.CurrentAction = "Cancelled by user"
		rec = s.upsertAgent(rec, protocol.EventAgentFailed)
	}
	return rec, nil
}

func (s *Server) handleListSessionAgents(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	sess, err := s.store.GetSession(sid)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	agents, active, total := s.listSessionAgents(sid)
	writeJSON(w, http.StatusOK, map[string]any{
		"agents":         agents,
		"active_count":   active,
		"total_count":    total,
		"execution_tier": engine.NormalizeExecutionTier(sess.ExecutionTier),
	})
}

func (s *Server) handleGetSessionAgent(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	aid := r.PathValue("aid")
	rec, ok := s.getAgent(sid, aid)
	if !ok {
		writeError(w, http.StatusNotFound, "agent not found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"agent": rec})
}

func (s *Server) handleSpawnSessionAgent(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Name            string `json:"name"`
		Role            string `json:"role"`
		Prompt          string `json:"prompt"`
		ModelRef        string `json:"model_ref"`
		ReasoningEffort string `json:"reasoning_effort"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	rec, err := s.spawnHelperAgent(sid, req.Name, req.Role, req.Prompt, req.ModelRef, req.ReasoningEffort)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"agent": rec})
}

func (s *Server) handleCancelSessionAgent(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	aid := r.PathValue("aid")
	rec, err := s.cancelAgent(sid, aid)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "agent": rec})
}

func (s *Server) handleListAllAgents(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	agents := s.listAllAgents()
	active := 0
	for _, a := range agents {
		if isActiveAgentStatus(a.Status) {
			active++
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"agents":       agents,
		"active_count": active,
		"total_count":  len(agents),
	})
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
