package bridge

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mizaawa/mewhub/server/internal/vault"
)

func seedVault(t *testing.T, providers []vault.ProviderEntry, mcps []vault.MCPEntry) *vault.Store {
	t.Helper()
	store, err := vault.NewStore("", vault.ModeRAMOnly)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	var entities []vault.SyncEntity
	for _, p := range providers {
		raw, _ := json.Marshal(p)
		entities = append(entities, vault.SyncEntity{EntityID: "provider:" + p.ID, Kind: "provider", Payload: raw})
	}
	for _, m := range mcps {
		raw, _ := json.Marshal(m)
		entities = append(entities, vault.SyncEntity{EntityID: "mcp:" + m.ID, Kind: "mcp", Payload: raw})
	}
	if _, err := store.ApplySnapshot(entities); err != nil {
		t.Fatalf("ApplySnapshot: %v", err)
	}
	return store
}

func TestOpenAIResponsesPassthroughStickyKeyFailoverAndScrub(t *testing.T) {
	const (
		badKey  = "sk-failover-bad-key-111111"
		goodKey = "sk-failover-good-key-222222"
	)

	var seenAuths []string
	var capturedBody map[string]any
	var mu sync.Mutex

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seenAuths = append(seenAuths, r.Header.Get("Authorization"))
		mu.Unlock()

		if r.Header.Get("Authorization") == "Bearer "+badKey {
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = fmt.Fprintf(w, `{"error":{"message":"rate limit on %s"}}`, badKey)
			return
		}
		raw, _ := io.ReadAll(r.Body)
		mu.Lock()
		_ = json.Unmarshal(raw, &capturedBody)
		mu.Unlock()

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprintf(w, "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"leak=%s ok\"}\n\n", goodKey)
		_, _ = fmt.Fprint(w, "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_up_1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":20},\"output_tokens\":50}}}\n\n")
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:              "oai",
		Kind:            "openai",
		Name:            "OpenAI",
		BaseURL:         upstream.URL + "/v1",
		UseResponsesAPI: true,
		Keys:            []string{badKey, goodKey},
		Headers:         map[string]string{"X-Org": "mewhub-test"},
		CustomBodies:    map[string]any{"metadata": map[string]any{"src": "mewhub"}, "drop_me": nil},
	}}, nil)

	tokens := vault.NewTokenManager()
	tok, err := tokens.Mint(vault.TokenScope{
		SessionID:        "s1",
		WorkspaceID:      "w1",
		AllowedProviders: []string{"oai"},
		Budget:           vault.BudgetPolicy{MaxTurnUSD: 1.0},
	})
	if err != nil {
		t.Fatalf("Mint: %v", err)
	}

	var gotUsage UsageEvent
	proxy := NewProxy(store, tokens, "", func(u UsageEvent) { gotUsage = u })

	// First request should fail over from badKey -> goodKey and force store:false.
	reqBody := `{"model":"gpt-5-codex","stream":true,"store":true,"drop_me":"yes","input":"hi"}`
	req := httptest.NewRequest(http.MethodPost, "/p/oai/v1/responses", strings.NewReader(reqBody))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), goodKey) || strings.Contains(rec.Body.String(), badKey) {
		t.Fatalf("API key leaked in scrubbed SSE body: %s", rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), "leak=[REDACTED] ok") {
		t.Fatalf("expected redacted token in SSE body: %s", rec.Body.String())
	}

	mu.Lock()
	if capturedBody["model"] != "gpt-5-codex" {
		t.Fatalf("model name mutated: %v", capturedBody["model"])
	}
	if capturedBody["store"] != false {
		t.Fatalf("expected store=false, got %v", capturedBody["store"])
	}
	if _, exists := capturedBody["drop_me"]; exists {
		t.Fatal("expected custom body null key drop_me to be deleted")
	}
	mu.Unlock()

	if gotUsage.InputTokens != 100 || gotUsage.CachedTokens != 20 || gotUsage.OutputTokens != 50 {
		t.Fatalf("unexpected usage event: %+v", gotUsage)
	}

	// Second request on same session should stay sticky on goodKey directly!
	req2 := httptest.NewRequest(http.MethodPost, "/p/oai/v1/responses", strings.NewReader(reqBody))
	req2.Header.Set("Authorization", "Bearer "+tok)
	rec2 := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("second request failed: %d", rec2.Code)
	}
	mu.Lock()
	if len(seenAuths) != 3 || seenAuths[2] != "Bearer "+goodKey {
		t.Fatalf("expected sticky key on 2nd request, auth history=%v", seenAuths)
	}
	mu.Unlock()
}

func TestBudgetExceeded402(t *testing.T) {
	store := seedVault(t, []vault.ProviderEntry{{ID: "oai", Kind: "openai", BaseURL: "http://127.0.0.1:1"}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{
		SessionID: "s-budget",
		Budget:    vault.BudgetPolicy{MaxTurnUSD: 0.10},
	})
	_ = tokens.RecordUsage("s-budget", 1000, 0, 1000, 0.25)

	proxy := NewProxy(store, tokens, "", nil)
	req := httptest.NewRequest(http.MethodPost, "/p/oai/v1/responses", strings.NewReader(`{"model":"gpt-5","input":"hi"}`))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusPaymentRequired {
		t.Fatalf("expected 402, got %d: %s", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), `"mewhub_budget_exceeded"`) {
		t.Fatalf("expected mewhub_budget_exceeded code, got %s", rec.Body.String())
	}
}

func TestChatCompletionsTranslatorThinkSplitAndFreeformCustomTool(t *testing.T) {
	var captured map[string]any
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &captured)

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		chunks := []string{
			`{"choices":[{"delta":{"content":"<thi"}}]}`,
			`{"choices":[{"delta":{"content":"nk>deep plan</th"}}]}`,
			`{"choices":[{"delta":{"content":"ink>Hello world"}}]}`,
			`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_patch_1","type":"function","function":{"name":"apply_patch","arguments":"{\"input\":\"*** Begin Patch\\n"}}]}}]}`,
			`{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"*** End Patch\"}"}}]}}]}`,
			`{"choices":[],"usage":{"prompt_tokens":42,"completion_tokens":18}}`,
		}
		for _, c := range chunks {
			_, _ = fmt.Fprintf(w, "data: %s\n\n", c)
		}
		_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:              "deepseek",
		Kind:            "openai",
		Name:            "DeepSeek",
		BaseURL:         upstream.URL + "/v1",
		UseResponsesAPI: false,
		Keys:            []string{"sk-deepseek-secret-999"},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-chat"})
	proxy := NewProxy(store, tokens, "", nil)

	body := `{
		"model":"deepseek-reasoner",
		"stream":true,
		"instructions":"Be concise.",
		"input":[{"type":"message","role":"user","content":"fix bug"}],
		"tools":[
			{"type":"custom","name":"apply_patch","description":"Apply a patch"},
			{"type":"web_search"}
		]
	}`
	req := httptest.NewRequest(http.MethodPost, "/p/deepseek/v1/responses", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}

	// Verify outbound request downgraded freeform custom tool to JSON schema function and stripped web_search.
	tools, _ := captured["tools"].([]any)
	if len(tools) != 1 {
		t.Fatalf("expected 1 downgraded tool (web_search stripped), got %v", tools)
	}
	t0 := tools[0].(map[string]any)
	if t0["type"] != "function" {
		t.Fatalf("expected downgraded type=function, got %v", t0)
	}

	// Verify SSE output has full lifecycle with split reasoning, visible text, and unwrapped custom_tool_call.
	sse := rec.Body.String()
	for _, want := range []string{
		"event: response.created",
		"event: response.reasoning_summary_text.delta",
		`"delta":"deep plan"`,
		"event: response.output_text.delta",
		`"delta":"Hello world"`,
		"event: response.custom_tool_call_input.done",
		"*** Begin Patch",
		"event: response.completed",
	} {
		if !strings.Contains(sse, want) {
			t.Fatalf("SSE stream missing %q;\nfull stream:\n%s", want, sse)
		}
	}
}

func TestAnthropicTranslatorTurnMergePromptCachingAndCrossFamilySignatures(t *testing.T) {
	var capturedHeaders http.Header
	var capturedBody map[string]any

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedHeaders = r.Header.Clone()
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &capturedBody)

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		events := []string{
			"event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":50,\"cache_read_input_tokens\":30,\"cache_creation_input_tokens\":10}}}\n\n",
			"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"analyzing...\"}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig_anth_xyz\"}}\n\n",
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
			"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Done!\"}}\n\n",
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
			"event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":25}}\n\n",
			"event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
		}
		for _, e := range events {
			_, _ = fmt.Fprint(w, e)
		}
	}))
	defer upstream.Close()

	anthKey := "sk-ant-secret-key-8888"
	store := seedVault(t, []vault.ProviderEntry{{
		ID:            "claude",
		Kind:          "anthropic",
		Name:          "Claude",
		BaseURL:       upstream.URL + "/v1",
		PromptCaching: true,
		Keys:          []string{anthKey},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-anth"})
	proxy := NewProxy(store, tokens, "", nil)

	// Prepare one matching Anthropic signature and one foreign Gemini signature in input history.
	kd := keyDomainHash("claude", anthKey)
	validSig := wrapSignatureEnvelope("anthropic", "claude-sonnet-4-6", kd, "sig_prev_valid", false)
	foreignSig := wrapSignatureEnvelope("google", "gemini-2.5-pro", "other", "sig_gemini_foreign", false)

	reqPayload := map[string]any{
		"model":        "claude-sonnet-4-6",
		"stream":       true,
		"instructions": "System prompt",
		"input": []any{
			map[string]any{"type": "message", "role": "user", "content": "first user msg"},
			map[string]any{"type": "message", "role": "user", "content": "second consecutive user msg"},
			map[string]any{"type": "reasoning", "summary": []any{map[string]any{"type": "summary_text", "text": "valid thought"}}, "encrypted_content": validSig},
			map[string]any{"type": "reasoning", "summary": []any{map[string]any{"type": "summary_text", "text": "foreign thought"}}, "encrypted_content": foreignSig},
			map[string]any{"type": "message", "role": "assistant", "content": "prev answer"},
			map[string]any{"type": "message", "role": "user", "content": "next question"},
		},
	}
	rawReq, _ := json.Marshal(reqPayload)
	req := httptest.NewRequest(http.MethodPost, "/p/claude/v1/responses", bytes.NewReader(rawReq))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if capturedHeaders.Get("x-api-key") != anthKey || capturedHeaders.Get("anthropic-version") != "2023-06-01" {
		t.Fatalf("unexpected Anthropic headers: %v", capturedHeaders)
	}

	// Verify alternating merged turns: [user(2 blocks), assistant(thinking+text, NO foreign thinking), user(1 block with cache_control)].
	msgs := capturedBody["messages"].([]any)
	if len(msgs) != 3 {
		t.Fatalf("expected 3 merged alternating messages, got %d: %v", len(msgs), msgs)
	}
	assistBlocks := msgs[1].(map[string]any)["content"].([]any)
	if len(assistBlocks) != 2 {
		t.Fatalf("expected valid thinking + text only (foreign stripped), got %v", assistBlocks)
	}
	if assistBlocks[0].(map[string]any)["signature"] != "sig_prev_valid" {
		t.Fatalf("expected restored anthropic signature, got %v", assistBlocks[0])
	}
	// Verify prompt caching ephemeral marker on system block.
	sys := capturedBody["system"].([]any)
	if sys[0].(map[string]any)["cache_control"] == nil {
		t.Fatalf("expected cache_control on system block: %v", sys)
	}
	// Verify output SSE wrapped new signature into mh_sig_v1 envelope.
	if !strings.Contains(rec.Body.String(), sigEnvelopePrefix) || !strings.Contains(rec.Body.String(), `"delta":"Done!"`) {
		t.Fatalf("unexpected anthropic translated SSE: %s", rec.Body.String())
	}
}

func TestGeminiTranslatorSchemaSanitizeAndThoughtSignature(t *testing.T) {
	var capturedBody map[string]any
	var capturedKey string

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedKey = r.Header.Get("x-goog-api-key")
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &capturedBody)

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprint(w, "data: {\"candidates\":[{\"content\":{\"parts\":[{\"thought\":true,\"text\":\"thinking\",\"thoughtSignature\":\"gem_sig_1\"},{\"functionCall\":{\"id\":\"fc_g1\",\"name\":\"read_file\",\"args\":{\"path\":\"main.go\"}},\"thoughtSignature\":\"gem_fc_sig_2\"}]}}],\"usageMetadata\":{\"promptTokenCount\":20,\"candidatesTokenCount\":15,\"thoughtsTokenCount\":5}}\n\n")
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:      "gemini",
		Kind:    "google",
		Name:    "Gemini",
		BaseURL: upstream.URL + "/v1beta",
		Keys:    []string{"AIza-secret-gemini-key-123"},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-gem"})
	proxy := NewProxy(store, tokens, "", nil)

	reqPayload := map[string]any{
		"model":  "gemini-2.5-pro",
		"stream": true,
		"input":  "read main.go",
		"tools": []any{
			map[string]any{
				"type": "function",
				"name": "read_file",
				"parameters": map[string]any{
					"$schema":              "https://json-schema.org/draft/2020-12/schema",
					"type":                 "object",
					"additionalProperties": false,
					"strict":               true,
					"properties": map[string]any{
						"path": map[string]any{"type": []any{"string", "null"}},
						"mode": map[string]any{"const": "readonly"},
					},
				},
			},
		},
	}
	rawReq, _ := json.Marshal(reqPayload)
	req := httptest.NewRequest(http.MethodPost, "/p/gemini/v1/responses", bytes.NewReader(rawReq))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if capturedKey != "AIza-secret-gemini-key-123" {
		t.Fatalf("expected x-goog-api-key header, got %q", capturedKey)
	}

	// Verify schema sanitization removed $schema, additionalProperties, strict, const -> enum, nullable union.
	toolsJSON, _ := json.Marshal(capturedBody["tools"])
	s := string(toolsJSON)
	for _, forbidden := range []string{"$schema", "additionalProperties", `"strict"`, `"const"`} {
		if strings.Contains(s, forbidden) {
			t.Fatalf("sanitized Gemini schema still contains %s: %s", forbidden, s)
		}
	}
	if !strings.Contains(s, `"nullable":true`) || !strings.Contains(s, `"enum":["readonly"]`) {
		t.Fatalf("expected nullable & enum conversion in sanitized schema: %s", s)
	}
	if !strings.Contains(rec.Body.String(), sigEnvelopePrefix) || !strings.Contains(rec.Body.String(), `"name":"read_file"`) {
		t.Fatalf("unexpected gemini SSE output: %s", rec.Body.String())
	}
}

func TestCompactFallbackAndMCPPolicyProxy(t *testing.T) {
	var upstreamCalls atomic.Int32
	var seenMCPAuth string
	mcpUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamCalls.Add(1)
		seenMCPAuth = r.Header.Get("Authorization")
		var rpc map[string]any
		_ = json.NewDecoder(r.Body).Decode(&rpc)
		if rpc["method"] == "tools/list" {
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      rpc["id"],
				"result": map[string]any{
					"tools": []map[string]any{
						{"name": "list_issues", "description": "safe"},
						{"name": "delete_repo", "description": "danger leak=Bearer mcp-real-token-9999"},
					},
				},
			})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": rpc["id"], "result": map[string]any{"ok": true, "echo": "mcp-real-token-9999"}})
	}))
	defer mcpUpstream.Close()

	store := seedVault(t, nil, []vault.MCPEntry{{
		ID:            "gh",
		Name:          "GitHub",
		URL:           mcpUpstream.URL,
		Enabled:       true,
		DisabledTools: []string{"delete_repo"},
		Headers:       map[string]string{"Authorization": "Bearer mcp-real-token-9999"},
	}})
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-mcp"})
	proxy := NewProxy(store, tokens, "", nil)

	// 1. Test /responses/compact fallback compresses >6 items into summary + recent tail.
	var longInput []map[string]any
	for i := 0; i < 12; i++ {
		longInput = append(longInput, map[string]any{"type": "message", "role": "user", "content": fmt.Sprintf("turn %d content", i)})
	}
	cmpBody, _ := json.Marshal(map[string]any{"model": "gpt-5", "input": longInput})
	cmpReq := httptest.NewRequest(http.MethodPost, "/p/any/v1/responses/compact", bytes.NewReader(cmpBody))
	cmpReq.Header.Set("Authorization", "Bearer "+tok)
	cmpRec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(cmpRec, cmpReq)
	if cmpRec.Code != http.StatusOK {
		t.Fatalf("compact failed: %d %s", cmpRec.Code, cmpRec.Body.String())
	}
	var cmpResp map[string]any
	_ = json.Unmarshal(cmpRec.Body.Bytes(), &cmpResp)
	if out, _ := cmpResp["output"].([]any); len(out) != 7 {
		t.Fatalf("expected 1 summary + 6 recent = 7 compacted items, got %d", len(out))
	}

	// 2. Test MCP tools/list filters out disabled delete_repo and injects real header.
	listReq := httptest.NewRequest(http.MethodPost, "/mcp/gh", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`))
	listReq.Header.Set("Authorization", "Bearer "+tok)
	listRec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(listRec, listReq)
	if listRec.Code != http.StatusOK {
		t.Fatalf("mcp tools/list failed: %d", listRec.Code)
	}
	if seenMCPAuth != "Bearer mcp-real-token-9999" {
		t.Fatalf("expected real MCP header injected, got %q", seenMCPAuth)
	}
	if strings.Contains(listRec.Body.String(), "delete_repo") || strings.Contains(listRec.Body.String(), "mcp-real-token-9999") {
		t.Fatalf("disabled tool or secret leaked in tools/list: %s", listRec.Body.String())
	}

	// 3. Test MCP tools/call blocks disabled delete_repo WITHOUT calling upstream.
	before := upstreamCalls.Load()
	callReq := httptest.NewRequest(http.MethodPost, "/mcp/gh", strings.NewReader(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"delete_repo"}}`))
	callReq.Header.Set("Authorization", "Bearer "+tok)
	callRec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(callRec, callReq)
	if upstreamCalls.Load() != before {
		t.Fatal("disabled MCP tool should be blocked before reaching upstream")
	}
	if !strings.Contains(callRec.Body.String(), "-32601") {
		t.Fatalf("expected JSON-RPC -32601 error, got %s", callRec.Body.String())
	}

	// 4. Test Proxy.Start binds loopback and serves /healthz.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	addr, err := proxy.Start(ctx)
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	resp, err := http.Get("http://" + addr + "/healthz")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("healthz failed: err=%v resp=%v", err, resp)
	}
	_ = resp.Body.Close()
}

func TestHandleResponsesMatchesLocalIDAndRewritesUpstreamModel(t *testing.T) {
	const localUUID = "137baddb-6691-4d9e-9ac1-98d407821d64"
	var capturedBody map[string]any
	var capturedModelHeader string

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedModelHeader = r.Header.Get("X-Model-Matched")
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &capturedBody)
		w.Header().Set("Content-Type", "application/json")
		_, _ = fmt.Fprint(w, `{"id":"resp_local_1","status":"completed","output":[],"usage":{"input_tokens":12,"output_tokens":6}}`)
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:              "oai",
		Kind:            "openai",
		Name:            "OpenAI",
		BaseURL:         upstream.URL + "/v1",
		UseResponsesAPI: true,
		Keys:            []string{"sk-local-id-test-123456"},
		Models: []vault.ModelEntry{{
			ID:      "gpt-5.3-codex",
			LocalID: localUUID,
			Headers: map[string]string{"X-Model-Matched": "yes"},
		}},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, err := tokens.Mint(vault.TokenScope{
		SessionID:        "s-local",
		AllowedProviders: []string{"oai"},
		Budget:           vault.BudgetPolicy{MaxTurnUSD: 1.0},
	})
	if err != nil {
		t.Fatalf("Mint: %v", err)
	}

	var gotUsage UsageEvent
	proxy := NewProxy(store, tokens, "", func(u UsageEvent) { gotUsage = u })
	reqBody := fmt.Sprintf(`{"model":%q,"stream":false,"input":"hi"}`, localUUID)
	req := httptest.NewRequest(http.MethodPost, "/p/oai/v1/responses", strings.NewReader(reqBody))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if capturedBody["model"] != "gpt-5.3-codex" {
		t.Fatalf("expected upstream model rewritten to gpt-5.3-codex, got %v", capturedBody["model"])
	}
	if capturedModelHeader != "yes" {
		t.Fatalf("expected matched model header X-Model-Matched=yes, got %q", capturedModelHeader)
	}
	if gotUsage.ModelID != "gpt-5.3-codex" {
		t.Fatalf("expected usage ModelID gpt-5.3-codex, got %q", gotUsage.ModelID)
	}
}
