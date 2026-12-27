package bridge

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mizaawa/mewhub/server/internal/vault"
)

// UsageEvent reports normalized token and USD consumption for a single upstream
// model request handled by Proxy.
type UsageEvent struct {
	SessionID       string  `json:"session_id"`
	ProviderID      string  `json:"provider_id"`
	ModelID         string  `json:"model_id"`
	InputTokens     int64   `json:"input_tokens"`
	CachedTokens    int64   `json:"cached_tokens"`
	OutputTokens    int64   `json:"output_tokens"`
	ReasoningTokens int64   `json:"reasoning_tokens"`
	EstimatedUSD    float64 `json:"estimated_usd"`
}

// Proxy is the loopback zero-leak Vault & Protocol Bridge serving OpenAI
// Responses endpoints, a built-in /responses/compact fallback, and an MCP proxy.
type Proxy struct {
	store   *vault.Store
	tokens  *vault.TokenManager
	pricing *PricingTable
	onUsage func(UsageEvent)

	baseClient *http.Client
	respCache  *boundedResponseCache
	sigSide    *signatureSideTable

	stickyMu  sync.Mutex
	stickyIdx map[string]int

	mcpRateMu  sync.Mutex
	mcpRateWin map[string][]time.Time

	mux *http.ServeMux
}

// NewProxy creates a loopback bridge proxy backed by store and tokens.
func NewProxy(
	store *vault.Store,
	tokens *vault.TokenManager,
	pricingPath string,
	onUsage func(UsageEvent),
) *Proxy {
	p := &Proxy{
		store:   store,
		tokens:  tokens,
		pricing: loadPricingTable(pricingPath),
		onUsage: onUsage,
		baseClient: &http.Client{
			Timeout: 10 * time.Minute,
		},
		respCache:  newBoundedResponseCache(512),
		sigSide:    newSignatureSideTable(1024),
		stickyIdx:  make(map[string]int),
		mcpRateWin: make(map[string][]time.Time),
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", p.handleHealthz)
	mux.HandleFunc("POST /p/{provider_id}/v1/responses", p.handleResponses)
	mux.HandleFunc("POST /p/{provider_id}/v1/responses/compact", p.handleCompact)
	mux.HandleFunc("/mcp/{mcp_id}", p.handleMCP)
	mux.HandleFunc("/mcp/{mcp_id}/{rest...}", p.handleMCP)
	p.mux = mux
	return p
}

// Handler returns the HTTP handler for direct use in unit tests.
func (p *Proxy) Handler() http.Handler {
	return p.mux
}

// Start binds an ephemeral loopback listener (127.0.0.1:0) and serves until ctx
// is canceled, returning the bound address (e.g. "127.0.0.1:41234").
func (p *Proxy) Start(ctx context.Context) (string, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", fmt.Errorf("bridge: listen loopback: %w", err)
	}
	srv := &http.Server{
		Handler:           p.mux,
		ReadHeaderTimeout: 30 * time.Second,
	}
	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutCtx)
	}()
	go func() {
		_ = srv.Serve(ln)
	}()
	return ln.Addr().String(), nil
}

func (p *Proxy) handleHealthz(w http.ResponseWriter, _ *http.Request) {
	writeScrubbedJSON(w, http.StatusOK, map[string]any{"status": "ok"}, nil)
}

func (p *Proxy) authenticateRequest(r *http.Request) (vault.TokenScope, bool) {
	if p.tokens == nil {
		return vault.TokenScope{}, false
	}
	tok := extractBearerToken(r)
	if tok == "" {
		return vault.TokenScope{}, false
	}
	return p.tokens.Validate(tok)
}

func extractBearerToken(r *http.Request) string {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(auth) > 7 && strings.EqualFold(auth[:7], "Bearer ") {
		return strings.TrimSpace(auth[7:])
	}
	if key := strings.TrimSpace(r.Header.Get("x-api-key")); key != "" {
		return key
	}
	if key := strings.TrimSpace(r.Header.Get("x-goog-api-key")); key != "" {
		return key
	}
	return ""
}

func (p *Proxy) newScrubber() *vault.Scrubber {
	if p.store == nil {
		return vault.NewScrubber(nil)
	}
	return vault.NewScrubber(p.store.AllActiveSecrets())
}

func (p *Proxy) handleResponses(w http.ResponseWriter, r *http.Request) {
	scrubber := p.newScrubber()
	scope, ok := p.authenticateRequest(r)
	if !ok {
		writeBridgeError(w, http.StatusUnauthorized, "unauthorized", "invalid or expired MewHub session token", scrubber)
		return
	}

	providerID := r.PathValue("provider_id")
	if len(scope.AllowedProviders) > 0 && !slices.Contains(scope.AllowedProviders, providerID) {
		writeBridgeError(w, http.StatusForbidden, "provider_not_allowed", "provider not allowed for this session token", scrubber)
		return
	}

	if err := p.tokens.CheckBudget(scope.SessionID); err != nil {
		writeBridgeError(w, http.StatusPaymentRequired, "mewhub_budget_exceeded", err.Error(), scrubber)
		return
	}

	if p.store == nil {
		writeBridgeError(w, http.StatusServiceUnavailable, "vault_unavailable", "vault store is not initialized", scrubber)
		return
	}
	provider, ok := p.store.GetProvider(providerID)
	if !ok {
		writeBridgeError(w, http.StatusNotFound, "provider_not_found", fmt.Sprintf("provider %q not found in vault", providerID), scrubber)
		return
	}

	bodyBytes, err := io.ReadAll(io.LimitReader(r.Body, 32<<20))
	if err != nil {
		writeBridgeError(w, http.StatusBadRequest, "read_body_failed", err.Error(), scrubber)
		return
	}
	var req map[string]any
	if err := json.Unmarshal(bodyBytes, &req); err != nil {
		writeBridgeError(w, http.StatusBadRequest, "invalid_json", err.Error(), scrubber)
		return
	}

	// Expand previous_response_id from local bounded history cache into stateless
	// input[] so store:false and non-OpenAI upstreams never break multi-turn chains.
	if prevID := asString(req["previous_response_id"]); prevID != "" {
		if prevItems, found := p.respCache.Get(prevID); found {
			curItems := normalizeInputItems(req["input"])
			merged := make([]any, 0, len(prevItems)+len(curItems))
			merged = append(merged, prevItems...)
			for _, ci := range curItems {
				merged = append(merged, ci)
			}
			req["input"] = merged
		}
		delete(req, "previous_response_id")
	}

	modelID := asString(req["model"])
	var modelCfg *vault.ModelEntry
	for i := range provider.Models {
		if provider.Models[i].ID == modelID || (provider.Models[i].LocalID != "" && provider.Models[i].LocalID == modelID) {
			m := provider.Models[i]
			modelCfg = &m
			if m.ID != "" && m.ID != modelID {
				modelID = m.ID
				req["model"] = modelID
			}
			break
		}
	}

	stream := asBool(req["stream"], false)
	kind := normalizeProviderKind(provider)
	keys := provider.Keys
	if len(keys) == 0 {
		keys = []string{""}
	}
	startIdx := p.stickyKeyIndex(scope.SessionID, providerID, len(keys))
	client := p.clientForProvider(provider)

	var (
		upstreamResp  *http.Response
		usedKey       string
		usedKeyIdx    int
		freeformTools map[string]bool
	)

	for attempt := 0; attempt < len(keys); attempt++ {
		idx := (startIdx + attempt) % len(keys)
		apiKey := keys[idx]
		kd := keyDomainHash(providerID, apiKey)

		upReq, ff, buildErr := p.buildUpstreamRequest(r.Context(), kind, provider, modelCfg, req, apiKey, kd, stream)
		if buildErr != nil {
			writeBridgeError(w, http.StatusBadRequest, "build_request_failed", buildErr.Error(), scrubber)
			return
		}
		freeformTools = ff

		resp, doErr := client.Do(upReq)
		if doErr != nil {
			if attempt+1 < len(keys) {
				continue
			}
			writeBridgeError(w, http.StatusBadGateway, "upstream_unreachable", doErr.Error(), scrubber)
			return
		}

		if shouldFailoverStatus(resp.StatusCode) && attempt+1 < len(keys) {
			_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
			_ = resp.Body.Close()
			continue
		}

		upstreamResp = resp
		usedKey = apiKey
		usedKeyIdx = idx
		break
	}

	if upstreamResp == nil {
		writeBridgeError(w, http.StatusBadGateway, "upstream_failed", "no upstream response available", scrubber)
		return
	}
	defer upstreamResp.Body.Close()

	// Update sticky key index so subsequent turns stay warm on the healthy key.
	p.setStickyKeyIndex(scope.SessionID, providerID, usedKeyIdx)

	if upstreamResp.StatusCode >= 400 {
		rawErr, _ := io.ReadAll(io.LimitReader(upstreamResp.Body, 1<<20))
		scrubbedErr := scrubber.ScrubBytes(rawErr)
		ct := upstreamResp.Header.Get("Content-Type")
		if ct == "" {
			ct = "application/json; charset=utf-8"
		}
		w.Header().Set("Content-Type", ct)
		w.WriteHeader(upstreamResp.StatusCode)
		_, _ = w.Write(scrubbedErr)
		return
	}

	kd := keyDomainHash(providerID, usedKey)
	var (
		respID      string
		outputItems []any
		usage       UsageEvent
		transErr    error
	)

	switch kind {
	case "openai_responses":
		if stream {
			respID, outputItems, usage, transErr = p.passthroughResponsesStream(w, upstreamResp.Body, scrubber)
		} else {
			raw, readErr := io.ReadAll(upstreamResp.Body)
			if readErr != nil {
				transErr = readErr
			} else {
				respID, outputItems, usage, transErr = p.passthroughResponsesJSON(w, raw, scrubber)
			}
		}
	case "openai_chat":
		if stream {
			respID, outputItems, usage, transErr = p.streamChatToResponses(w, upstreamResp.Body, modelID, freeformTools, scrubber)
		} else {
			raw, readErr := io.ReadAll(upstreamResp.Body)
			if readErr != nil {
				transErr = readErr
			} else {
				respID, outputItems, usage, transErr = p.nonStreamChatToResponses(w, raw, modelID, freeformTools, scrubber)
			}
		}
	case "anthropic":
		if stream {
			respID, outputItems, usage, transErr = p.streamAnthropicToResponses(w, upstreamResp.Body, modelID, kd, freeformTools, scrubber)
		} else {
			raw, readErr := io.ReadAll(upstreamResp.Body)
			if readErr != nil {
				transErr = readErr
			} else {
				respID, outputItems, usage, transErr = p.nonStreamAnthropicToResponses(w, raw, modelID, kd, freeformTools, scrubber)
			}
		}
	case "google":
		if stream {
			respID, outputItems, usage, transErr = p.streamGeminiToResponses(w, upstreamResp.Body, modelID, kd, freeformTools, scrubber)
		} else {
			raw, readErr := io.ReadAll(upstreamResp.Body)
			if readErr != nil {
				transErr = readErr
			} else {
				respID, outputItems, usage, transErr = p.nonStreamGeminiToResponses(w, raw, modelID, kd, freeformTools, scrubber)
			}
		}
	default:
		writeBridgeError(w, http.StatusBadRequest, "unsupported_provider_kind", "unsupported provider kind "+provider.Kind, scrubber)
		return
	}

	if transErr != nil && !stream {
		writeBridgeError(w, http.StatusBadGateway, "translate_failed", transErr.Error(), scrubber)
		return
	}

	// Cache full turn items for future previous_response_id expansion.
	if respID != "" {
		inItems := normalizeInputItems(req["input"])
		full := make([]any, 0, len(inItems)+len(outputItems))
		for _, it := range inItems {
			full = append(full, it)
		}
		full = append(full, outputItems...)
		p.respCache.Put(respID, full)
	}

	// Record usage & notify callback.
	usage.SessionID = scope.SessionID
	usage.ProviderID = providerID
	usage.ModelID = modelID
	usage.EstimatedUSD = p.pricing.EstimateUSD(modelID, usage.InputTokens, usage.CachedTokens, usage.OutputTokens, usage.ReasoningTokens)
	if usage.InputTokens > 0 || usage.OutputTokens > 0 || usage.ReasoningTokens > 0 {
		_ = p.tokens.RecordUsage(scope.SessionID, usage.InputTokens, usage.CachedTokens, usage.OutputTokens, usage.EstimatedUSD)
		if p.onUsage != nil {
			p.onUsage(usage)
		}
	}
}

func (p *Proxy) buildUpstreamRequest(
	ctx context.Context,
	kind string,
	provider vault.ProviderEntry,
	modelCfg *vault.ModelEntry,
	req map[string]any,
	apiKey string,
	keyDomain string,
	stream bool,
) (*http.Request, map[string]bool, error) {
	modelID := asString(req["model"])
	var (
		targetURL     string
		payload       map[string]any
		freeformTools map[string]bool
	)

	switch kind {
	case "openai_responses":
		path := provider.ResponsesPath
		if strings.TrimSpace(path) == "" {
			path = "/responses"
		}
		targetURL = joinBaseAndPath(provider.BaseURL, path)
		payload = shallowCloneMap(req)
		payload["store"] = false
		mergeCustomBodies(payload, provider.CustomBodies)
		if modelCfg != nil {
			mergeCustomBodies(payload, modelCfg.CustomBodies)
		}

	case "openai_chat":
		path := provider.ChatPath
		if strings.TrimSpace(path) == "" {
			path = "/chat/completions"
		}
		targetURL = joinBaseAndPath(provider.BaseURL, path)
		payload, freeformTools = buildChatCompletionsRequest(req, provider, modelCfg)

	case "anthropic":
		targetURL = joinBaseAndPath(provider.BaseURL, "/messages")
		payload, freeformTools = buildAnthropicRequest(req, provider, modelCfg, keyDomain)

	case "google":
		action := ":generateContent"
		if stream {
			action = ":streamGenerateContent?alt=sse"
		}
		targetURL = joinBaseAndPath(provider.BaseURL, "/models/"+url.PathEscape(modelID)+action)
		payload, freeformTools = p.buildGeminiRequest(req, provider, modelCfg, keyDomain)

	default:
		return nil, nil, fmt.Errorf("unsupported kind %q", kind)
	}

	raw, err := json.Marshal(payload)
	if err != nil {
		return nil, nil, err
	}
	upReq, err := http.NewRequestWithContext(ctx, http.MethodPost, targetURL, bytes.NewReader(raw))
	if err != nil {
		return nil, nil, err
	}
	upReq.Header.Set("Content-Type", "application/json")
	if stream {
		upReq.Header.Set("Accept", "text/event-stream")
	}

	// Inject custom non-secret headers, model headers, secret headers, then vendor auth.
	for k, v := range provider.Headers {
		upReq.Header.Set(k, v)
	}
	if modelCfg != nil {
		for k, v := range modelCfg.Headers {
			upReq.Header.Set(k, v)
		}
	}
	for k, v := range provider.SecretHeaders {
		upReq.Header.Set(k, v)
	}

	switch kind {
	case "openai_responses", "openai_chat":
		if apiKey != "" {
			upReq.Header.Set("Authorization", "Bearer "+apiKey)
		}
	case "anthropic":
		upReq.Header.Set("anthropic-version", anthropicAPIVersion)
		if apiKey != "" {
			upReq.Header.Set("x-api-key", apiKey)
		}
	case "google":
		if apiKey != "" {
			if provider.Vertex {
				upReq.Header.Set("Authorization", "Bearer "+apiKey)
			} else {
				upReq.Header.Set("x-goog-api-key", apiKey)
			}
		}
	}

	return upReq, freeformTools, nil
}

func (p *Proxy) passthroughResponsesStream(
	w http.ResponseWriter,
	upstreamBody io.Reader,
	scrubber *vault.Scrubber,
) (respID string, outputItems []any, usage UsageEvent, err error) {
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)

	err = readSSEStream(upstreamBody, func(frame sseFrame) error {
		scrubbedData := string(scrubber.ScrubBytes([]byte(frame.Data)))
		if frame.Event != "" {
			_, _ = fmt.Fprintf(w, "event: %s\n", frame.Event)
		}
		_, _ = fmt.Fprintf(w, "data: %s\n\n", scrubbedData)
		if flusher != nil {
			flusher.Flush()
		}

		// Parse completed event for usage & response cache.
		if frame.Event == "response.completed" || strings.Contains(frame.Data, `"response.completed"`) {
			var ev map[string]any
			if json.Unmarshal([]byte(frame.Data), &ev) == nil {
				if resp, ok := ev["response"].(map[string]any); ok {
					respID = asString(resp["id"])
					if out, ok := resp["output"].([]any); ok {
						outputItems = out
					}
					if u, ok := resp["usage"].(map[string]any); ok {
						extractResponsesUsage(u, &usage)
					}
				}
			}
		}
		return nil
	})
	return respID, outputItems, usage, err
}

func (p *Proxy) passthroughResponsesJSON(
	w http.ResponseWriter,
	raw []byte,
	scrubber *vault.Scrubber,
) (respID string, outputItems []any, usage UsageEvent, err error) {
	var resp map[string]any
	if json.Unmarshal(raw, &resp) == nil {
		respID = asString(resp["id"])
		if out, ok := resp["output"].([]any); ok {
			outputItems = out
		}
		if u, ok := resp["usage"].(map[string]any); ok {
			extractResponsesUsage(u, &usage)
		}
	}
	cleaned := scrubber.ScrubBytes(raw)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(cleaned)
	return respID, outputItems, usage, nil
}

// handleCompact implements POST /p/{provider_id}/v1/responses/compact as a
// built-in fallback compactor (preventing openai/codex#62809 infinite loops on
// third-party providers that lack remote compaction).
func (p *Proxy) handleCompact(w http.ResponseWriter, r *http.Request) {
	scrubber := p.newScrubber()
	scope, ok := p.authenticateRequest(r)
	if !ok {
		writeBridgeError(w, http.StatusUnauthorized, "unauthorized", "invalid or expired MewHub session token", scrubber)
		return
	}
	if err := p.tokens.CheckBudget(scope.SessionID); err != nil {
		writeBridgeError(w, http.StatusPaymentRequired, "mewhub_budget_exceeded", err.Error(), scrubber)
		return
	}

	bodyBytes, err := io.ReadAll(io.LimitReader(r.Body, 32<<20))
	if err != nil {
		writeBridgeError(w, http.StatusBadRequest, "read_body_failed", err.Error(), scrubber)
		return
	}
	var req map[string]any
	if err := json.Unmarshal(bodyBytes, &req); err != nil {
		writeBridgeError(w, http.StatusBadRequest, "invalid_json", err.Error(), scrubber)
		return
	}

	items := normalizeInputItems(req["input"])
	compacted, estIn, estOut := compactConversationItems(items, asString(req["instructions"]))

	respObj := map[string]any{
		"id":         newID("resp_cmp"),
		"object":     "response.compaction",
		"created_at": time.Now().Unix(),
		"model":      asString(req["model"]),
		"output":     compacted,
		"usage": map[string]any{
			"input_tokens":  estIn,
			"output_tokens": estOut,
			"total_tokens":  estIn + estOut,
		},
	}
	writeScrubbedJSON(w, http.StatusOK, respObj, scrubber)
}

func compactConversationItems(items []map[string]any, instructions string) ([]any, int64, int64) {
	const keepTail = 6
	var totalChars int
	for _, it := range items {
		b, _ := json.Marshal(it)
		totalChars += len(b)
	}
	estIn := int64(totalChars/4 + 1)

	if len(items) <= keepTail {
		out := make([]any, 0, len(items))
		for _, it := range items {
			out = append(out, it)
		}
		return out, estIn, estIn
	}

	older := items[:len(items)-keepTail]
	recent := items[len(items)-keepTail:]

	var summary strings.Builder
	summary.WriteString("[MewHub Context Compaction Summary]\n")
	if strings.TrimSpace(instructions) != "" {
		summary.WriteString("Active goal context preserved.\n")
	}
	summary.WriteString(fmt.Sprintf("Compacted %d earlier turn items:\n", len(older)))
	for i, it := range older {
		if summary.Len() > 3200 {
			summary.WriteString(fmt.Sprintf("... (%d additional older items omitted)\n", len(older)-i))
			break
		}
		role := asString(it["role"])
		t := asString(it["type"])
		snippet := ""
		switch t {
		case "function_call", "custom_tool_call":
			snippet = fmt.Sprintf("called tool %s", asString(it["name"]))
		case "function_call_output", "custom_tool_call_output":
			snippet = truncateRunes(stringifyOutput(it["output"]), 140)
		case "reasoning":
			snippet = truncateRunes(extractReasoningText(it), 120)
		default:
			snippet = truncateRunes(extractPlainText(it["content"]), 180)
		}
		if snippet == "" {
			continue
		}
		label := role
		if label == "" {
			label = t
		}
		summary.WriteString(fmt.Sprintf("- [%s] %s\n", label, strings.ReplaceAll(snippet, "\n", " ")))
	}

	summaryText := summary.String()
	out := make([]any, 0, len(recent)+1)
	out = append(out, map[string]any{
		"id":     newID("msg_cmp"),
		"type":   "message",
		"role":   "assistant",
		"status": "completed",
		"content": []map[string]any{
			{
				"type":        "output_text",
				"text":        summaryText,
				"annotations": []any{},
			},
		},
	})
	for _, it := range recent {
		out = append(out, it)
	}
	outBytes, _ := json.Marshal(out)
	estOut := int64(len(outBytes)/4 + 1)
	return out, estIn, estOut
}

// handleMCP proxies ANY /mcp/{mcp_id} requests outside the sandbox, injecting
// real MCPEntry.Headers and enforcing MCPEntry.DisabledTools on tools/list and
// tools/call.
func (p *Proxy) handleMCP(w http.ResponseWriter, r *http.Request) {
	scrubber := p.newScrubber()
	scope, ok := p.authenticateRequest(r)
	if !ok {
		writeBridgeError(w, http.StatusUnauthorized, "unauthorized", "invalid or expired MewHub session token", scrubber)
		return
	}
	if !p.allowMCPRate(scope.SessionID) {
		writeBridgeError(w, http.StatusTooManyRequests, "mcp_rate_limited", "session MCP request rate limit exceeded", scrubber)
		return
	}

	mcpID := r.PathValue("mcp_id")
	if p.store == nil {
		writeBridgeError(w, http.StatusServiceUnavailable, "vault_unavailable", "vault store is not initialized", scrubber)
		return
	}
	mcp, ok := p.store.GetMCP(mcpID)
	if !ok {
		writeBridgeError(w, http.StatusNotFound, "mcp_not_found", fmt.Sprintf("mcp %q not found", mcpID), scrubber)
		return
	}
	if !mcp.Enabled {
		writeBridgeError(w, http.StatusForbidden, "mcp_disabled", fmt.Sprintf("mcp %q is disabled", mcpID), scrubber)
		return
	}

	disabledSet := make(map[string]bool, len(mcp.DisabledTools))
	for _, dt := range mcp.DisabledTools {
		disabledSet[strings.TrimSpace(dt)] = true
	}

	var reqBody []byte
	var rpcMethod string
	if r.Body != nil {
		var err error
		reqBody, err = io.ReadAll(io.LimitReader(r.Body, 16<<20))
		if err != nil {
			writeBridgeError(w, http.StatusBadRequest, "read_body_failed", err.Error(), scrubber)
			return
		}
		if len(reqBody) > 0 {
			var rpc map[string]any
			if json.Unmarshal(reqBody, &rpc) == nil {
				rpcMethod = asString(rpc["method"])
				if rpcMethod == "tools/call" && len(disabledSet) > 0 {
					if params, ok := rpc["params"].(map[string]any); ok {
						toolName := asString(params["name"])
						if disabledSet[toolName] {
							writeScrubbedJSON(w, http.StatusOK, map[string]any{
								"jsonrpc": "2.0",
								"id":      rpc["id"],
								"error": map[string]any{
									"code":    -32601,
									"message": fmt.Sprintf("tool %q is disabled by MewHub MCP policy", toolName),
								},
							}, scrubber)
							return
						}
					}
				}
			}
		}
	}

	targetURL := mcp.URL
	if rest := r.PathValue("rest"); rest != "" {
		targetURL = joinBaseAndPath(mcp.URL, "/"+rest)
	}
	if r.URL.RawQuery != "" {
		if strings.Contains(targetURL, "?") {
			targetURL += "&" + r.URL.RawQuery
		} else {
			targetURL += "?" + r.URL.RawQuery
		}
	}

	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, targetURL, bytes.NewReader(reqBody))
	if err != nil {
		writeBridgeError(w, http.StatusBadRequest, "invalid_mcp_url", err.Error(), scrubber)
		return
	}
	// Copy safe headers while stripping MewHub pseudo-token Authorization.
	for k, vals := range r.Header {
		if strings.EqualFold(k, "Authorization") || strings.EqualFold(k, "Host") || strings.EqualFold(k, "Content-Length") {
			continue
		}
		for _, v := range vals {
			upReq.Header.Add(k, v)
		}
	}
	// Inject real MCP credentials outside sandbox.
	for k, v := range mcp.Headers {
		upReq.Header.Set(k, v)
	}

	resp, err := p.baseClient.Do(upReq)
	if err != nil {
		writeBridgeError(w, http.StatusBadGateway, "mcp_upstream_error", err.Error(), scrubber)
		return
	}
	defer resp.Body.Close()

	ct := resp.Header.Get("Content-Type")
	isSSE := strings.Contains(strings.ToLower(ct), "text/event-stream")

	for k, vals := range resp.Header {
		if strings.EqualFold(k, "Content-Length") {
			continue
		}
		for _, v := range vals {
			w.Header().Add(k, v)
		}
	}

	if isSSE {
		w.WriteHeader(resp.StatusCode)
		flusher, _ := w.(http.Flusher)
		_ = readSSEStream(resp.Body, func(frame sseFrame) error {
			data := frame.Data
			if rpcMethod == "tools/list" && len(disabledSet) > 0 {
				if filtered, ok := filterMCPToolsListJSON([]byte(data), disabledSet); ok {
					data = string(filtered)
				}
			}
			scrubbed := scrubber.ScrubBytes([]byte(data))
			if frame.Event != "" {
				_, _ = fmt.Fprintf(w, "event: %s\n", frame.Event)
			}
			_, _ = fmt.Fprintf(w, "data: %s\n\n", scrubbed)
			if flusher != nil {
				flusher.Flush()
			}
			return nil
		})
		return
	}

	rawResp, err := io.ReadAll(io.LimitReader(resp.Body, 32<<20))
	if err != nil {
		writeBridgeError(w, http.StatusBadGateway, "mcp_read_error", err.Error(), scrubber)
		return
	}
	if rpcMethod == "tools/list" && len(disabledSet) > 0 {
		if filtered, ok := filterMCPToolsListJSON(rawResp, disabledSet); ok {
			rawResp = filtered
		}
	}
	cleaned := scrubber.ScrubBytes(rawResp)
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(cleaned)
}

func filterMCPToolsListJSON(raw []byte, disabled map[string]bool) ([]byte, bool) {
	var doc map[string]any
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, false
	}
	result, ok := doc["result"].(map[string]any)
	if !ok {
		return nil, false
	}
	tools, ok := result["tools"].([]any)
	if !ok {
		return nil, false
	}
	kept := make([]any, 0, len(tools))
	for _, rt := range tools {
		tm, ok := rt.(map[string]any)
		if !ok {
			kept = append(kept, rt)
			continue
		}
		if disabled[asString(tm["name"])] {
			continue
		}
		kept = append(kept, rt)
	}
	result["tools"] = kept
	out, err := json.Marshal(doc)
	if err != nil {
		return nil, false
	}
	return out, true
}

func (p *Proxy) allowMCPRate(sessionID string) bool {
	const (
		maxReqPerMinute = 120
		window          = time.Minute
	)
	now := time.Now()
	cutoff := now.Add(-window)

	p.mcpRateMu.Lock()
	defer p.mcpRateMu.Unlock()

	ts := p.mcpRateWin[sessionID]
	kept := ts[:0]
	for _, t := range ts {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	if len(kept) >= maxReqPerMinute {
		p.mcpRateWin[sessionID] = kept
		return false
	}
	p.mcpRateWin[sessionID] = append(kept, now)
	return true
}

func (p *Proxy) stickyKeyIndex(sessionID, providerID string, keyCount int) int {
	if keyCount <= 1 {
		return 0
	}
	p.stickyMu.Lock()
	defer p.stickyMu.Unlock()
	idx := p.stickyIdx[sessionID+":"+providerID]
	if idx < 0 || idx >= keyCount {
		idx = 0
	}
	return idx
}

func (p *Proxy) setStickyKeyIndex(sessionID, providerID string, idx int) {
	p.stickyMu.Lock()
	defer p.stickyMu.Unlock()
	p.stickyIdx[sessionID+":"+providerID] = idx
}

func (p *Proxy) clientForProvider(provider vault.ProviderEntry) *http.Client {
	if strings.TrimSpace(provider.UpstreamProxy) == "" {
		return p.baseClient
	}
	u, err := url.Parse(strings.TrimSpace(provider.UpstreamProxy))
	if err != nil || u.Scheme == "" {
		return p.baseClient
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.Proxy = http.ProxyURL(u)
	return &http.Client{
		Transport: tr,
		Timeout:   10 * time.Minute,
	}
}

func normalizeProviderKind(provider vault.ProviderEntry) string {
	k := strings.ToLower(strings.TrimSpace(provider.Kind))
	if provider.Vertex || k == "google" || k == "gemini" || k == "vertex" {
		return "google"
	}
	if k == "anthropic" || k == "claude" {
		return "anthropic"
	}
	if provider.UseResponsesAPI {
		return "openai_responses"
	}
	return "openai_chat"
}

func shouldFailoverStatus(code int) bool {
	return code == http.StatusUnauthorized ||
		code == http.StatusPaymentRequired ||
		code == http.StatusTooManyRequests ||
		code >= 500
}

func extractResponsesUsage(u map[string]any, dst *UsageEvent) {
	if v := asInt64(u["input_tokens"]); v > 0 {
		dst.InputTokens = v
	}
	if v := asInt64(u["output_tokens"]); v > 0 {
		dst.OutputTokens = v
	}
	if d, ok := u["input_tokens_details"].(map[string]any); ok {
		if v := asInt64(d["cached_tokens"]); v > 0 {
			dst.CachedTokens = v
		}
	}
	if d, ok := u["output_tokens_details"].(map[string]any); ok {
		if v := asInt64(d["reasoning_tokens"]); v > 0 {
			dst.ReasoningTokens = v
		}
	}
}

func writeBridgeError(w http.ResponseWriter, status int, code, msg string, scrubber *vault.Scrubber) {
	writeScrubbedJSON(w, status, map[string]any{
		"error": map[string]any{
			"code":    code,
			"type":    code,
			"message": msg,
		},
	}, scrubber)
}

func normalizeInputItems(raw any) []map[string]any {
	switch v := raw.(type) {
	case string:
		if v == "" {
			return nil
		}
		return []map[string]any{{"type": "message", "role": "user", "content": v}}
	case []any:
		out := make([]map[string]any, 0, len(v))
		for _, elem := range v {
			if m, ok := elem.(map[string]any); ok {
				out = append(out, m)
			} else if s, ok := elem.(string); ok {
				out = append(out, map[string]any{"type": "message", "role": "user", "content": s})
			}
		}
		return out
	default:
		return nil
	}
}

func extractReasoningText(item map[string]any) string {
	if s := asString(item["text"]); s != "" {
		return s
	}
	if summary, ok := item["summary"].([]any); ok {
		var b strings.Builder
		for _, elem := range summary {
			if m, ok := elem.(map[string]any); ok {
				if txt := asString(m["text"]); txt != "" {
					if b.Len() > 0 {
						b.WriteByte('\n')
					}
					b.WriteString(txt)
				}
			}
		}
		return b.String()
	}
	return ""
}

func extractPlainText(content any) string {
	switch c := content.(type) {
	case string:
		return c
	case []any:
		var b strings.Builder
		for _, raw := range c {
			if m, ok := raw.(map[string]any); ok {
				if txt := asString(m["text"]); txt != "" {
					if b.Len() > 0 {
						b.WriteByte('\n')
					}
					b.WriteString(txt)
				}
			}
		}
		return b.String()
	default:
		return ""
	}
}

func stringifyOutput(v any) string {
	switch val := v.(type) {
	case string:
		return val
	case nil:
		return ""
	default:
		b, err := json.Marshal(val)
		if err != nil {
			return fmt.Sprint(val)
		}
		return string(b)
	}
}

func parseJSONObjectOrEmpty(s string) map[string]any {
	s = strings.TrimSpace(s)
	if s == "" {
		return map[string]any{}
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(s), &m); err != nil || m == nil {
		return map[string]any{}
	}
	return m
}

func parseDataURI(uri string) (mediaType, b64 string, ok bool) {
	if !strings.HasPrefix(uri, "data:") {
		return "", "", false
	}
	rest := strings.TrimPrefix(uri, "data:")
	meta, data, found := strings.Cut(rest, ",")
	if !found {
		return "", "", false
	}
	if !strings.HasSuffix(meta, ";base64") {
		return "", "", false
	}
	return strings.TrimSuffix(meta, ";base64"), data, true
}

func isHostedOpenAITool(toolType string) bool {
	switch strings.ToLower(strings.TrimSpace(toolType)) {
	case "web_search", "web_search_preview", "web_search_preview_2025_03_11", "image_generation", "code_interpreter", "file_search":
		return true
	default:
		return false
	}
}

func mergeCustomBodies(dst map[string]any, custom map[string]any) {
	for k, v := range custom {
		if v == nil {
			delete(dst, k)
		} else {
			dst[k] = v
		}
	}
}

func shallowCloneMap(src map[string]any) map[string]any {
	dst := make(map[string]any, len(src))
	for k, v := range src {
		dst[k] = v
	}
	return dst
}

func joinBaseAndPath(base, suffix string) string {
	base = strings.TrimRight(strings.TrimSpace(base), "/")
	if suffix == "" {
		return base
	}
	if !strings.HasPrefix(suffix, "/") {
		suffix = "/" + suffix
	}
	return base + suffix
}

func newID(prefix string) string {
	b := make([]byte, 8)
	_, _ = rand.Read(b)
	return prefix + "_" + hex.EncodeToString(b)
}

func asString(v any) string {
	if v == nil {
		return ""
	}
	if s, ok := v.(string); ok {
		return s
	}
	return ""
}

func asBool(v any, fallback bool) bool {
	if b, ok := v.(bool); ok {
		return b
	}
	return fallback
}

func asInt64(v any) int64 {
	switch n := v.(type) {
	case float64:
		return int64(n)
	case int64:
		return n
	case int:
		return int64(n)
	case json.Number:
		i, _ := n.Int64()
		return i
	case string:
		i, _ := strconv.ParseInt(n, 10, 64)
		return i
	default:
		return 0
	}
}

func truncateRunes(s string, max int) string {
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	return string(r[:max]) + "..."
}

var _ = errors.Is
