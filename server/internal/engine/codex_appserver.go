package engine

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
)

// CodexAppServerAdapter drives Tier-1 `codex app-server --listen stdio://`.
type CodexAppServerAdapter struct {
	DefaultBinaryPath string
}

func (a *CodexAppServerAdapter) ID() string { return EngineCodexAppServer }

func (a *CodexAppServerAdapter) Capabilities() EngineCapabilities {
	bin := a.resolveBinary("")
	_, err := os.Stat(bin)
	if err != nil {
		if _, lpErr := exec.LookPath("codex"); lpErr == nil {
			err = nil
		}
	}
	return EngineCapabilities{
		ID:               EngineCodexAppServer,
		Name:             "Codex CLI (App Server)",
		MidTurnSteer:     true,
		ThreadFork:       true,
		StructuredDiff:   true,
		GranularApproval: true,
		MCPNative:        true,
		ImageInput:       true,
		CostTelemetry:    true,
		PtyAttach:        false,
		ProtocolVersion:  "codex-appserver-v2",
		Available:        err == nil,
	}
}

func (a *CodexAppServerAdapter) resolveBinary(override string) string {
	if override != "" {
		return override
	}
	if a.DefaultBinaryPath != "" {
		return a.DefaultBinaryPath
	}
	return "codex"
}

func (a *CodexAppServerAdapter) StartWorker(ctx context.Context, cfg LaunchConfig, cb Callbacks) (Worker, error) {
	cfg.CodexBinary = a.resolveBinary(cfg.CodexBinary)
	if cfg.ApprovalTimeout <= 0 {
		cfg.ApprovalTimeout = DefaultApprovalTimeout
	}
	if cfg.IdleSleepTimeout <= 0 {
		cfg.IdleSleepTimeout = DefaultIdleSleep
	}
	if _, err := WriteCodexConfigTOML(cfg); err != nil {
		return nil, err
	}

	w := &codexAppServerWorker{
		cfg:             cfg,
		cb:              cb,
		pendingCalls:    make(map[int64]chan rpcResponseMsg),
		pendingApproval: make(map[string]*activeApproval),
		pendingTurns:    make(map[string]*pendingTurnMeta),
		lastActivity:    time.Now(),
		stopIdleCh:      make(chan struct{}),
	}
	if err := w.ensureStarted(ctx); err != nil {
		return nil, err
	}
	go w.idleMonitorLoop()
	return w, nil
}

type rpcResponseMsg struct {
	Result json.RawMessage
	Err    *rpcErrorObj
}

type rpcErrorObj struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type pendingTurnMeta struct {
	prompt      string
	images      []string
	clientMsgID string
	consumed    bool
}

type activeApproval struct {
	approvalID string
	rpcID      json.RawMessage
	turnID     string
	timer      *time.Timer
	resolved   bool
}

type codexAppServerWorker struct {
	cfg LaunchConfig
	cb  Callbacks

	procMu          sync.Mutex
	cmd             *exec.Cmd
	stdin           io.WriteCloser
	writeMu         sync.Mutex
	running         bool
	initializing    bool
	closed          bool
	threadID        string
	activeTurnID    string
	pendingTurns    map[string]*pendingTurnMeta
	lastPendingTurn *pendingTurnMeta
	lastActivity    time.Time
	nextReqID       atomic.Int64
	stopIdleCh      chan struct{}
	stopIdleOnce    sync.Once

	callsMu      sync.Mutex
	pendingCalls map[int64]chan rpcResponseMsg

	apprMu          sync.Mutex
	pendingApproval map[string]*activeApproval
}

func (w *codexAppServerWorker) EngineID() string { return EngineCodexAppServer }

func (w *codexAppServerWorker) PID() int {
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if w.cmd != nil && w.cmd.Process != nil {
		return w.cmd.Process.Pid
	}
	return 0
}

func (w *codexAppServerWorker) touch() {
	w.procMu.Lock()
	w.lastActivity = time.Now()
	w.procMu.Unlock()
}

func (w *codexAppServerWorker) ensureStarted(ctx context.Context) error {
	w.procMu.Lock()
	if w.closed {
		w.procMu.Unlock()
		return errors.New("worker is closed")
	}
	if w.running {
		w.procMu.Unlock()
		return nil
	}

	// Refresh config.toml in case provider/session token rotated before wake.
	if _, err := WriteCodexConfigTOML(w.cfg); err != nil {
		w.procMu.Unlock()
		return err
	}

	cmd := exec.Command(w.cfg.CodexBinary, "app-server", "--listen", "stdio://")
	if w.cfg.WorkspacePath != "" {
		cmd.Dir = w.cfg.WorkspacePath
	}
	cmd.Env = BuildSubprocessEnv(w.cfg)
	sandbox.ConfigureProcessGroup(cmd)

	stdin, err := cmd.StdinPipe()
	if err != nil {
		w.procMu.Unlock()
		return fmt.Errorf("codex stdin pipe: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		w.procMu.Unlock()
		return fmt.Errorf("codex stdout pipe: %w", err)
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		w.procMu.Unlock()
		return fmt.Errorf("codex stderr pipe: %w", err)
	}

	if err := cmd.Start(); err != nil {
		w.procMu.Unlock()
		return fmt.Errorf("start codex app-server (%s): %w", w.cfg.CodexBinary, err)
	}

	w.cmd = cmd
	w.stdin = stdin
	w.running = true
	w.initializing = true
	w.lastActivity = time.Now()
	savedThread := w.threadID
	w.procMu.Unlock()

	defer func() {
		w.procMu.Lock()
		w.initializing = false
		w.lastActivity = time.Now()
		w.procMu.Unlock()
	}()

	go w.readStdoutLoop(stdout, cmd)
	go w.drainStderr(stderr)

	// Perform JSON-RPC 2.0 initialize handshake.
	initParams := map[string]any{
		"clientInfo": map[string]any{
			"name":    "mewhub-daemon",
			"version": "2.2.0",
		},
		"capabilities": map[string]any{
			"experimentalApi": true,
		},
	}
	if _, err := w.callWithRetry(ctx, "initialize", initParams); err != nil {
		_ = w.stopProcess()
		return fmt.Errorf("codex initialize: %w", err)
	}
	_ = w.sendNotify("initialized", map[string]any{})

	// Transparent wake: if sleeping worker had a previous threadID, automatically call thread/resume!
	if savedThread != "" {
		if _, err := w.callWithRetry(ctx, "thread/resume", map[string]any{
			"threadId": savedThread,
		}); err != nil {
			w.emit(protocol.EventSystemNotice, "", "", map[string]any{
				"severity": "warning",
				"message":  fmt.Sprintf("thread/resume after wake returned error: %v", err),
			})
		}
	}
	return nil
}

func (w *codexAppServerWorker) idleMonitorLoop() {
	checkEvery := w.cfg.IdleSleepTimeout / 4
	if checkEvery < 50*time.Millisecond {
		checkEvery = 50 * time.Millisecond
	}
	if checkEvery > 30*time.Second {
		checkEvery = 30 * time.Second
	}
	ticker := time.NewTicker(checkEvery)
	defer ticker.Stop()

	for {
		select {
		case <-w.stopIdleCh:
			return
		case <-ticker.C:
			w.procMu.Lock()
			shouldSleep := w.running && !w.initializing && w.activeTurnID == "" && time.Since(w.lastActivity) >= w.cfg.IdleSleepTimeout
			w.procMu.Unlock()

			if shouldSleep && w.pendingApprovalCount() == 0 {
				_ = w.stopProcess()
				w.emit(protocol.EventSystemNotice, "", "", map[string]any{
					"severity": "info",
					"code":     "worker_idle_sleep",
					"message":  "Codex worker entered idle sleep to conserve memory; will auto-resume on next message",
				})
			}
		}
	}
}

func (w *codexAppServerWorker) pendingApprovalCount() int {
	w.apprMu.Lock()
	defer w.apprMu.Unlock()
	return len(w.pendingApproval)
}

func (w *codexAppServerWorker) stopProcess() error {
	w.procMu.Lock()
	cmd := w.cmd
	stdin := w.stdin
	w.running = false
	w.cmd = nil
	w.stdin = nil
	w.procMu.Unlock()

	if stdin != nil {
		_ = stdin.Close()
	}
	if cmd != nil && cmd.Process != nil {
		_ = sandbox.KillProcessGroup(cmd.Process.Pid, 1500*time.Millisecond)
		_ = cmd.Wait()
	}

	// Fail any in-flight RPC calls cleanly.
	w.callsMu.Lock()
	for id, ch := range w.pendingCalls {
		ch <- rpcResponseMsg{Err: &rpcErrorObj{Code: -32000, Message: "worker process stopped"}}
		delete(w.pendingCalls, id)
	}
	w.callsMu.Unlock()
	return nil
}

func (w *codexAppServerWorker) Close() error {
	w.stopIdleOnce.Do(func() { close(w.stopIdleCh) })
	w.procMu.Lock()
	w.closed = true
	w.procMu.Unlock()

	// Cancel approval timeout timers.
	w.apprMu.Lock()
	for id, a := range w.pendingApproval {
		if a.timer != nil {
			a.timer.Stop()
		}
		delete(w.pendingApproval, id)
	}
	w.apprMu.Unlock()

	return w.stopProcess()
}

func (w *codexAppServerWorker) StartThread(ctx context.Context) (string, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", err
	}
	w.touch()
	params := map[string]any{
		"cwd":            w.cfg.WorkspacePath,
		"approvalPolicy": NormalizeCodexApprovalPolicy(w.cfg.ApprovalPolicy),
		"sandbox":        NormalizeCodexSandboxMode(w.cfg.ApprovalPolicy, w.cfg.SandboxMode),
	}
	if w.cfg.ModelID != "" {
		params["model"] = w.cfg.ModelID
	}
	raw, err := w.callWithRetry(ctx, "thread/start", params)
	if err != nil {
		return "", err
	}
	tid := extractIDField(raw, "thread", "threadId", "id")
	if tid == "" {
		tid = "thr_" + uuid.NewString()
	}
	w.procMu.Lock()
	w.threadID = tid
	w.procMu.Unlock()
	return tid, nil
}

func (w *codexAppServerWorker) ResumeThread(ctx context.Context, threadID string) error {
	w.procMu.Lock()
	w.threadID = threadID
	running := w.running
	w.procMu.Unlock()

	if !running {
		return w.ensureStarted(ctx)
	}
	w.touch()
	_, err := w.callWithRetry(ctx, "thread/resume", map[string]any{"threadId": threadID})
	return err
}

func (w *codexAppServerWorker) ForkThread(ctx context.Context, threadID string) (string, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", err
	}
	w.touch()
	if threadID == "" {
		w.procMu.Lock()
		threadID = w.threadID
		w.procMu.Unlock()
	}
	raw, err := w.callWithRetry(ctx, "thread/fork", map[string]any{"threadId": threadID})
	if err != nil {
		return "", err
	}
	newID := extractIDField(raw, "thread", "threadId", "id")
	if newID == "" {
		newID = "thr_" + uuid.NewString()
	}
	return newID, nil
}

// CompactThread invokes Codex app-server's native thread/compact JSON-RPC method.
func (w *codexAppServerWorker) CompactThread(ctx context.Context) error {
	if err := w.ensureStarted(ctx); err != nil {
		return err
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		return errors.New("no active thread to compact")
	}
	_, err := w.callWithRetry(ctx, "thread/compact", map[string]any{
		"threadId": tid,
	})
	return err
}

// StartReview invokes Codex app-server's native review/start JSON-RPC method in inline delivery mode.
func (w *codexAppServerWorker) StartReview(ctx context.Context, instructions, baseBranch string) (string, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", err
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		var err error
		tid, err = w.StartThread(ctx)
		if err != nil {
			return "", err
		}
	}
	target := map[string]any{"type": "uncommittedChanges"}
	if br := strings.TrimSpace(baseBranch); br != "" {
		target = map[string]any{"type": "baseBranch", "branch": br}
	} else if inst := strings.TrimSpace(instructions); inst != "" {
		target = map[string]any{"type": "custom", "instructions": inst}
	}
	params := map[string]any{
		"threadId": tid,
		"delivery": "inline",
		"target":   target,
	}
	if inst := strings.TrimSpace(instructions); inst != "" {
		params["instructions"] = inst
	}
	raw, err := w.callWithRetry(ctx, "review/start", params)
	if err != nil {
		return "", err
	}
	turnID := extractIDField(raw, "turn", "turnId", "id")
	if turnID == "" {
		turnID = extractIDField(raw, "review", "reviewId", "id")
	}
	if turnID == "" {
		turnID = "trn_" + uuid.NewString()
	}
	w.procMu.Lock()
	w.activeTurnID = turnID
	w.procMu.Unlock()
	return turnID, nil
}

func (w *codexAppServerWorker) StartTurn(ctx context.Context, req TurnRequest) (string, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", err
	}
	w.touch()

	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		var err error
		tid, err = w.StartThread(ctx)
		if err != nil {
			return "", err
		}
	}

	input := []map[string]any{
		{"type": "text", "text": req.Prompt},
	}
	for _, img := range req.Images {
		if img != "" {
			input = append(input, map[string]any{"type": "image", "url": img})
		}
	}
	effectivePolicy := strings.TrimSpace(req.ApprovalPolicy)
	if effectivePolicy == "" {
		effectivePolicy = w.cfg.ApprovalPolicy
	}
	params := map[string]any{
		"threadId":       tid,
		"input":          input,
		"approvalPolicy": NormalizeCodexApprovalPolicy(effectivePolicy),
	}
	if req.ModelID != "" {
		params["model"] = req.ModelID
	}
	effRaw := req.ReasoningEffort
	if strings.TrimSpace(effRaw) == "" {
		effRaw = w.cfg.ReasoningEffort
	}
	if eff := MapCodexReasoningEffort(effRaw); eff != "" {
		params["effort"] = eff
	}

	meta := &pendingTurnMeta{
		prompt:      req.Prompt,
		images:      append([]string(nil), req.Images...),
		clientMsgID: req.ClientMsgID,
	}
	w.procMu.Lock()
	if w.pendingTurns == nil {
		w.pendingTurns = make(map[string]*pendingTurnMeta)
	}
	if req.TurnID != "" {
		w.pendingTurns[req.TurnID] = meta
	}
	w.lastPendingTurn = meta
	w.procMu.Unlock()

	raw, err := w.callWithRetry(ctx, "turn/start", params)
	if err != nil {
		w.procMu.Lock()
		if req.TurnID != "" && w.pendingTurns[req.TurnID] == meta {
			delete(w.pendingTurns, req.TurnID)
		}
		if w.lastPendingTurn == meta {
			w.lastPendingTurn = nil
		}
		w.procMu.Unlock()
		return "", err
	}
	turnID := extractIDField(raw, "turn", "turnId", "id")
	if turnID == "" {
		if req.TurnID != "" {
			turnID = req.TurnID
		} else {
			turnID = "trn_" + uuid.NewString()
		}
	}
	w.procMu.Lock()
	w.activeTurnID = turnID
	if !meta.consumed {
		w.pendingTurns[turnID] = meta
		if req.TurnID != "" && req.TurnID != turnID && w.pendingTurns[req.TurnID] == meta {
			delete(w.pendingTurns, req.TurnID)
		}
	}
	w.procMu.Unlock()
	return turnID, nil
}

func (w *codexAppServerWorker) SteerTurn(ctx context.Context, turnID, text string) error {
	if err := w.ensureStarted(ctx); err != nil {
		return err
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	if turnID == "" {
		turnID = w.activeTurnID
	}
	w.procMu.Unlock()

	_, err := w.callWithRetry(ctx, "turn/steer", map[string]any{
		"threadId": tid,
		"turnId":   turnID,
		"input":    []map[string]any{{"type": "text", "text": text}},
	})
	if err == nil {
		w.emit(protocol.EventTurnSteered, turnID, "", map[string]any{"text": text})
	}
	return err
}

func (w *codexAppServerWorker) InterruptTurn(ctx context.Context, turnID string) error {
	w.procMu.Lock()
	running := w.running
	tid := w.threadID
	if turnID == "" {
		turnID = w.activeTurnID
	}
	w.activeTurnID = ""
	w.procMu.Unlock()

	if !running {
		return nil
	}
	w.touch()
	_, err := w.callWithRetry(ctx, "turn/interrupt", map[string]any{
		"threadId": tid,
		"turnId":   turnID,
	})
	if err == nil {
		w.emit(protocol.EventTurnInterrupted, turnID, "", map[string]any{"reason": "user_interrupt"})
	}
	return err
}

func (w *codexAppServerWorker) ResolveApproval(ctx context.Context, approvalID, decision, steerText string) error {
	w.apprMu.Lock()
	appr, ok := w.pendingApproval[approvalID]
	if !ok || appr.resolved {
		w.apprMu.Unlock()
		return fmt.Errorf("approval %s not pending", approvalID)
	}
	appr.resolved = true
	if appr.timer != nil {
		appr.timer.Stop()
	}
	delete(w.pendingApproval, approvalID)
	w.apprMu.Unlock()

	codexDecision := mapDecisionToCodex(decision)
	result := map[string]any{"decision": codexDecision}
	if err := w.sendJSONRPCResponse(appr.rpcID, result); err != nil {
		return err
	}
	if w.cb.OnApprovalResolved != nil {
		w.cb.OnApprovalResolved(approvalID, decision, "user")
	}
	w.emit(protocol.EventApprovalResolved, appr.turnID, "", map[string]any{
		"approval_id": approvalID,
		"decision":    decision,
		"resolved_by": "user",
	})
	if decision == "deny_and_steer" && strings.TrimSpace(steerText) != "" {
		_ = w.SteerTurn(ctx, appr.turnID, steerText)
	}
	return nil
}

func mapDecisionToCodex(decision string) string {
	switch strings.ToLower(strings.TrimSpace(decision)) {
	case "allow_once", "accept", "approve":
		return "accept"
	case "allow_session", "acceptforsession", "allow_rule":
		return "acceptForSession"
	default:
		return "decline"
	}
}

func (w *codexAppServerWorker) callWithRetry(ctx context.Context, method string, params any) (json.RawMessage, error) {
	backoff := 100 * time.Millisecond
	for attempt := 0; attempt < 4; attempt++ {
		res, rpcErr, err := w.callOnce(ctx, method, params)
		if err != nil {
			return nil, err
		}
		if rpcErr == nil {
			return res, nil
		}
		// -32001 Server overloaded: exponential backoff retry per Codex app-server protocol.
		if rpcErr.Code == -32001 && attempt < 3 {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(backoff):
				backoff *= 2
				continue
			}
		}
		return nil, fmt.Errorf("codex rpc %s error %d: %s", method, rpcErr.Code, rpcErr.Message)
	}
	return nil, fmt.Errorf("codex rpc %s exhausted retries", method)
}

func (w *codexAppServerWorker) callOnce(ctx context.Context, method string, params any) (json.RawMessage, *rpcErrorObj, error) {
	id := w.nextReqID.Add(1)
	ch := make(chan rpcResponseMsg, 1)

	w.callsMu.Lock()
	w.pendingCalls[id] = ch
	w.callsMu.Unlock()

	defer func() {
		w.callsMu.Lock()
		delete(w.pendingCalls, id)
		w.callsMu.Unlock()
	}()

	req := map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	}
	if err := w.writeJSONLine(req); err != nil {
		return nil, nil, err
	}

	select {
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	case resp := <-ch:
		return resp.Result, resp.Err, nil
	}
}

func (w *codexAppServerWorker) sendNotify(method string, params any) error {
	return w.writeJSONLine(map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"params":  params,
	})
}

func (w *codexAppServerWorker) sendJSONRPCResponse(rawID json.RawMessage, result any) error {
	return w.writeJSONLine(map[string]any{
		"jsonrpc": "2.0",
		"id":      rawID,
		"result":  result,
	})
}

func (w *codexAppServerWorker) writeJSONLine(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	data = append(data, '\n')

	w.procMu.Lock()
	stdin := w.stdin
	w.procMu.Unlock()
	if stdin == nil {
		return errors.New("codex stdin unavailable")
	}

	w.writeMu.Lock()
	defer w.writeMu.Unlock()
	_, err = stdin.Write(data)
	return err
}

func (w *codexAppServerWorker) drainStderr(r io.Reader) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		// Suppress raw stderr noise unless critical.
	}
}

type incomingJSONRPC struct {
	ID     json.RawMessage `json:"id,omitempty"`
	Method string          `json:"method,omitempty"`
	Params json.RawMessage `json:"params,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  *rpcErrorObj    `json:"error,omitempty"`
}

func (w *codexAppServerWorker) readStdoutLoop(r io.Reader, ownerCmd *exec.Cmd) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 8*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var msg incomingJSONRPC
		if err := json.Unmarshal([]byte(line), &msg); err != nil {
			continue
		}
		w.touch()

		// 1. Response to our outgoing JSON-RPC call (Method == "" && ID != nil).
		if msg.Method == "" && len(msg.ID) > 0 {
			var numID int64
			if err := json.Unmarshal(msg.ID, &numID); err == nil {
				w.callsMu.Lock()
				ch, ok := w.pendingCalls[numID]
				if ok {
					delete(w.pendingCalls, numID)
				}
				w.callsMu.Unlock()
				if ok {
					ch <- rpcResponseMsg{Result: msg.Result, Err: msg.Error}
				}
			}
			continue
		}

		// 2. Server-initiated request requiring response (Method != "" && ID != nil) -> Approval Bridge!
		if msg.Method != "" && len(msg.ID) > 0 {
			w.handleServerRequest(msg)
			continue
		}

		// 3. Server notification (Method != "" && ID == nil) -> Map to MewHub Event Stream!
		if msg.Method != "" {
			w.handleNotification(msg.Method, msg.Params)
		}
	}

	// Process exited; mark not running if this was still the active process.
	w.procMu.Lock()
	if w.cmd == ownerCmd {
		w.running = false
		w.cmd = nil
		w.stdin = nil
		w.activeTurnID = ""
		w.pendingTurns = make(map[string]*pendingTurnMeta)
		w.lastPendingTurn = nil
	}
	w.procMu.Unlock()
}

func (w *codexAppServerWorker) handleServerRequest(msg incomingJSONRPC) {
	var params map[string]any
	_ = json.Unmarshal(msg.Params, &params)

	kind := "command"
	cmdStr := firstString(params, "command", "cmd", "parsedCmd")
	diffPreview := firstString(params, "diff", "patch", "changes")
	turnID := extractTurnID(params)
	if turnID == "" {
		w.procMu.Lock()
		turnID = w.activeTurnID
		w.procMu.Unlock()
	}

	switch {
	case strings.Contains(msg.Method, "fileChange"):
		kind = "file_change"
	case strings.Contains(msg.Method, "mcp") || strings.Contains(msg.Method, "elicitation"):
		kind = "mcp_tool"
	case strings.Contains(msg.Method, "permission"):
		kind = "permission_escalation"
	}

	var risk sandbox.RiskAssessment
	if kind == "command" {
		risk = sandbox.ClassifyCommand(cmdStr, w.cfg.WorkspacePath)
	} else if kind == "file_change" {
		risk = sandbox.RiskAssessment{Level: sandbox.RiskL1, Reasons: []string{"workspace file edit"}}
	} else {
		risk = sandbox.RiskAssessment{Level: sandbox.RiskL2, Reasons: []string{"external tool or permission request"}}
	}

	// Enforce auto-approval policy (L3 NEVER auto-approves!).
	if sandbox.ShouldAutoApprove(w.cfg.ApprovalPolicy, risk.Level) {
		_ = w.sendJSONRPCResponse(msg.ID, map[string]any{"decision": "accept"})
		w.emit(protocol.EventApprovalResolved, turnID, "", map[string]any{
			"approval_id": "auto_" + uuid.NewString(),
			"kind":        kind,
			"risk_level":  string(risk.Level),
			"decision":    "allow_once",
			"resolved_by": "policy_auto",
		})
		return
	}

	approvalID := "apr_" + uuid.NewString()
	expiresAt := time.Now().Add(w.cfg.ApprovalTimeout).UnixMilli()

	appr := &activeApproval{
		approvalID: approvalID,
		rpcID:      msg.ID,
		turnID:     turnID,
	}
	// Anti-zombie 30-minute timeout automatically replies "decline" if unanswered.
	appr.timer = time.AfterFunc(w.cfg.ApprovalTimeout, func() {
		w.apprMu.Lock()
		if appr.resolved {
			w.apprMu.Unlock()
			return
		}
		appr.resolved = true
		delete(w.pendingApproval, approvalID)
		w.apprMu.Unlock()

		_ = w.sendJSONRPCResponse(appr.rpcID, map[string]any{
			"decision": "decline",
			"reason":   "approval_timeout",
		})
		if w.cb.OnApprovalResolved != nil {
			w.cb.OnApprovalResolved(approvalID, "deny", "timeout")
		}
		w.emit(protocol.EventApprovalResolved, turnID, "", map[string]any{
			"approval_id": approvalID,
			"decision":    "deny",
			"resolved_by": "timeout",
		})
	})

	w.apprMu.Lock()
	w.pendingApproval[approvalID] = appr
	w.apprMu.Unlock()

	if w.cb.OnApprovalRequest != nil {
		w.cb.OnApprovalRequest(ApprovalNotice{
			ApprovalID:  approvalID,
			SessionID:   w.cfg.SessionID,
			TurnID:      turnID,
			RPCID:       string(msg.ID),
			Kind:        kind,
			Command:     cmdStr,
			DiffPreview: diffPreview,
			RiskLevel:   string(risk.Level),
			RiskReasons: risk.Reasons,
			ExpiresAt:   expiresAt,
		})
	}

	w.emit(protocol.EventApprovalRequested, turnID, "", map[string]any{
		"approval_id":  approvalID,
		"kind":         kind,
		"risk_level":   string(risk.Level),
		"risk_reasons": risk.Reasons,
		"command":      cmdStr,
		"diff_preview": diffPreview,
		"expires_at":   expiresAt,
	})
}

func (w *codexAppServerWorker) handleNotification(method string, rawParams json.RawMessage) {
	var p map[string]any
	_ = json.Unmarshal(rawParams, &p)
	if p == nil {
		p = map[string]any{}
	}
	turnID := extractTurnID(p)
	if turnID == "" {
		w.procMu.Lock()
		turnID = w.activeTurnID
		w.procMu.Unlock()
	}
	itemID := firstString(p, "itemId", "item_id")

	switch method {
	case "turn/started":
		payload := make(map[string]any, len(p)+4)
		for k, v := range p {
			payload[k] = v
		}
		var meta *pendingTurnMeta
		w.procMu.Lock()
		if turnID != "" {
			if m, ok := w.pendingTurns[turnID]; ok {
				meta = m
				delete(w.pendingTurns, turnID)
			}
		}
		if meta == nil && w.lastPendingTurn != nil {
			meta = w.lastPendingTurn
			w.lastPendingTurn = nil
		}
		if meta != nil && !meta.consumed {
			meta.consumed = true
			if w.lastPendingTurn == meta {
				w.lastPendingTurn = nil
			}
			for k, m := range w.pendingTurns {
				if m == meta {
					delete(w.pendingTurns, k)
				}
			}
		} else {
			meta = nil
		}
		w.procMu.Unlock()
		if meta != nil {
			if meta.prompt != "" {
				payload["prompt"] = meta.prompt
				payload["text"] = meta.prompt
			}
			if len(meta.images) > 0 {
				payload["attachments"] = meta.images
			}
			if meta.clientMsgID != "" {
				payload["client_msg_id"] = meta.clientMsgID
			}
		}
		w.emit(protocol.EventTurnStarted, turnID, "", payload)

	case "turn/completed":
		w.procMu.Lock()
		if w.activeTurnID == turnID {
			w.activeTurnID = ""
		}
		w.procMu.Unlock()
		status := strings.ToLower(strings.TrimSpace(firstString(p, "status")))
		if status == "" {
			if turnObj, ok := p["turn"].(map[string]any); ok {
				status = strings.ToLower(strings.TrimSpace(firstString(turnObj, "status")))
			}
		}
		errMsg := extractCodexErrorMessage(p)
		if status == "failed" || errMsg != "" {
			payload := make(map[string]any, len(p)+3)
			for k, v := range p {
				payload[k] = v
			}
			payload["error"] = errMsg
			payload["message"] = errMsg
			payload["status"] = "failed"
			w.emit(protocol.EventTurnFailed, turnID, "", payload)
		} else if status == "interrupted" {
			w.emit(protocol.EventTurnInterrupted, turnID, "", p)
		} else {
			w.emit(protocol.EventTurnCompleted, turnID, "", p)
		}

	case "item/agentMessage/delta":
		w.emit(protocol.EventMessageDelta, turnID, itemID, map[string]any{
			"delta": firstString(p, "delta", "text"),
		})

	case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
		w.emit(protocol.EventReasoningDelta, turnID, itemID, map[string]any{
			"delta": firstString(p, "delta", "text"),
		})

	case "item/commandExecution/outputDelta":
		w.emit(protocol.EventToolOutputDelta, turnID, itemID, map[string]any{
			"delta":  firstString(p, "delta", "chunk", "output"),
			"stream": firstString(p, "stream"),
		})

	case "turn/plan/updated":
		w.emit(protocol.EventPlanUpdated, turnID, "", p)

	case "turn/diff/updated":
		w.emit(protocol.EventFileDiffUpdated, turnID, "", p)

	case "thread/tokenUsage/updated":
		w.emit(protocol.EventUsageMetrics, turnID, "", p)

	case "item/started":
		item, _ := p["item"].(map[string]any)
		if item == nil {
			return
		}
		iid := firstString(item, "id")
		if iid == "" {
			iid = itemID
		}
		itemType := firstString(item, "type")
		if IsCollabItemType(itemType) {
			w.emit(protocol.EventAgentSpawned, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, "running"))
			return
		}
		switch strings.ToLower(itemType) {
		case "commandexecution", "command_execution", "filechange", "file_change", "mcptoolcall", "mcp_tool_call", "websearch", "web_search":
			w.emit(protocol.EventToolStarted, turnID, iid, map[string]any{
				"call_id":      iid,
				"kind":         mapCodexItemKind(itemType),
				"title":        firstString(item, "command", "tool", "title", "query", "path", "type"),
				"args_preview": firstString(item, "command", "query", "path"),
				"item":         item,
			})
		}

	case "item/completed":
		// Authoritative terminal truth: always emit final completed item to supersede any delta drift.
		item, _ := p["item"].(map[string]any)
		if item == nil {
			item = p
		}
		iid := firstString(item, "id")
		if iid == "" {
			iid = itemID
		}
		itemType := firstString(item, "type")
		if IsCollabItemType(itemType) {
			st := strings.ToLower(firstString(item, "status"))
			if st == "failed" || st == "error" || st == "cancelled" {
				w.emit(protocol.EventAgentFailed, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, st))
			} else {
				w.emit(protocol.EventAgentCompleted, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, "completed"))
			}
			return
		}
		switch strings.ToLower(itemType) {
		case "usermessage", "user_message":
			return
		case "agentmessage", "agent_message":
			w.emit(protocol.EventMessageCompleted, turnID, iid, map[string]any{
				"text": extractNestedText(item, "text", "content"),
				"item": item,
			})
		case "reasoning":
			w.emit(protocol.EventReasoningCompleted, turnID, iid, map[string]any{
				"text": extractNestedText(item, "summary", "text", "content"),
				"item": item,
			})
		case "plan":
			w.emit(protocol.EventPlanUpdated, turnID, iid, item)
		case "filechange", "file_change":
			diffPayload := make(map[string]any, len(item)+1)
			for k, v := range item {
				diffPayload[k] = v
			}
			if files := extractFileChangeEntries(item); len(files) > 0 {
				diffPayload["files"] = files
			}
			w.emit(protocol.EventFileDiffUpdated, turnID, iid, diffPayload)
			w.emit(protocol.EventToolCompleted, turnID, iid, map[string]any{
				"call_id": iid,
				"kind":    "file_edit",
				"status":  firstString(item, "status"),
				"item":    item,
			})
		default:
			w.emit(protocol.EventToolCompleted, turnID, iid, map[string]any{
				"call_id":   iid,
				"kind":      mapCodexItemKind(itemType),
				"status":    firstString(item, "status"),
				"exit_code": item["exitCode"],
				"output":    firstString(item, "aggregatedOutput", "output"),
				"item":      item,
			})
		}

	case "error":
		msg := strings.TrimSpace(extractCodexErrorMessage(p))
		if msg == "" {
			return
		}
		willRetry, _ := p["willRetry"].(bool)
		if willRetry {
			w.emit(protocol.EventSystemNotice, turnID, itemID, map[string]any{
				"severity":   "warning",
				"code":       "codex_retrying",
				"will_retry": true,
				"message":    msg,
			})
		} else {
			w.emit(protocol.EventSystemNotice, turnID, itemID, map[string]any{
				"severity": "error",
				"code":     "codex_error",
				"message":  msg,
			})
		}
	}
}

func (w *codexAppServerWorker) emit(evType, turnID, itemID string, payload map[string]any) {
	if w.cb.OnEvent != nil {
		w.cb.OnEvent(Event{
			SessionID: w.cfg.SessionID,
			TurnID:    turnID,
			ItemID:    itemID,
			Type:      evType,
			Payload:   payload,
		})
	}
}

func mapCodexItemKind(itemType string) string {
	switch strings.ToLower(itemType) {
	case "commandexecution", "command_execution":
		return "shell"
	case "filechange", "file_change":
		return "file_edit"
	case "mcptoolcall", "mcp_tool_call":
		return "mcp"
	case "websearch", "web_search":
		return "web_search"
	default:
		return "tool"
	}
}

func extractTurnID(p map[string]any) string {
	if id := firstString(p, "turnId", "turn_id"); id != "" {
		return id
	}
	if turnObj, ok := p["turn"].(map[string]any); ok {
		return firstString(turnObj, "id", "turnId", "turn_id")
	}
	return ""
}

func extractErrorObjectMessage(v any) string {
	switch e := v.(type) {
	case string:
		return strings.TrimSpace(e)
	case map[string]any:
		msg := strings.TrimSpace(firstString(e, "message", "error"))
		details := strings.TrimSpace(firstString(e, "additionalDetails", "additional_details", "details"))
		if msg != "" && details != "" && !strings.Contains(msg, details) {
			return msg + " (" + details + ")"
		}
		if msg != "" {
			return msg
		}
		return details
	default:
		return ""
	}
}

func extractCodexErrorMessage(p map[string]any) string {
	if p == nil {
		return ""
	}
	if msg := strings.TrimSpace(firstString(p, "message")); msg != "" {
		return msg
	}
	if msg := extractErrorObjectMessage(p["error"]); msg != "" {
		return msg
	}
	if turnObj, ok := p["turn"].(map[string]any); ok {
		if msg := extractErrorObjectMessage(turnObj["error"]); msg != "" {
			return msg
		}
		if msg := strings.TrimSpace(firstString(turnObj, "message")); msg != "" {
			return msg
		}
	}
	return ""
}

func extractNestedText(item map[string]any, keys ...string) string {
	for _, k := range keys {
		v, ok := item[k]
		if !ok || v == nil {
			continue
		}
		switch t := v.(type) {
		case string:
			if strings.TrimSpace(t) != "" {
				return t
			}
		case []string:
			var parts []string
			for _, s := range t {
				if s != "" {
					parts = append(parts, s)
				}
			}
			if len(parts) > 0 {
				return strings.Join(parts, "\n")
			}
		case []any:
			var parts []string
			for _, el := range t {
				switch elem := el.(type) {
				case string:
					if elem != "" {
						parts = append(parts, elem)
					}
				case map[string]any:
					if txt, ok := elem["text"].(string); ok && txt != "" {
						parts = append(parts, txt)
					}
				}
			}
			if len(parts) > 0 {
				return strings.Join(parts, "\n")
			}
		}
	}
	return ""
}

func extractFileChangeEntries(item map[string]any) []map[string]any {
	var raw []any
	if v, ok := item["files"].([]any); ok && len(v) > 0 {
		raw = v
	} else if v, ok := item["changes"].([]any); ok && len(v) > 0 {
		raw = v
	}
	if len(raw) == 0 {
		return nil
	}
	out := make([]map[string]any, 0, len(raw))
	for _, el := range raw {
		m, ok := el.(map[string]any)
		if !ok {
			continue
		}
		entry := make(map[string]any, len(m)+1)
		for k, v := range m {
			entry[k] = v
		}
		if _, hasStatus := entry["status"]; !hasStatus {
			switch kind := m["kind"].(type) {
			case string:
				if kind != "" {
					entry["status"] = kind
				}
			case map[string]any:
				if kt := firstString(kind, "type"); kt != "" {
					entry["status"] = kt
				}
			}
		}
		out = append(out, entry)
	}
	return out
}

func extractIDField(raw json.RawMessage, nestedObj string, keys ...string) string {
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return ""
	}
	if sub, ok := m[nestedObj].(map[string]any); ok {
		for _, k := range keys {
			if s, ok := sub[k].(string); ok && s != "" {
				return s
			}
		}
	}
	for _, k := range keys {
		if s, ok := m[k].(string); ok && s != "" {
			return s
		}
	}
	return ""
}

func firstString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k]; ok {
			switch s := v.(type) {
			case string:
				if s != "" {
					return s
				}
			case []any:
				var parts []string
				for _, el := range s {
					if str, ok := el.(string); ok {
						parts = append(parts, str)
					}
				}
				if len(parts) > 0 {
					return strings.Join(parts, " ")
				}
			}
		}
	}
	return ""
}
