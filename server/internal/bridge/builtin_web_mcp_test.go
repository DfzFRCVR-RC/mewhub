package bridge

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mizaawa/mewhub/server/internal/vault"
)

func seedVaultWithSearch(t *testing.T, search *vault.SearchEntry) (*vault.Store, *vault.TokenManager, string) {
	t.Helper()
	store, err := vault.NewStore("", vault.ModeRAMOnly)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	if search != nil {
		raw, _ := json.Marshal(*search)
		if _, err := store.ApplySnapshot([]vault.SyncEntity{
			{EntityID: "search:" + search.ID, Kind: "search", Payload: raw},
		}); err != nil {
			t.Fatalf("ApplySnapshot search: %v", err)
		}
	}
	tm := vault.NewTokenManager()
	tok, err := tm.Mint(vault.TokenScope{
		SessionID:   "ses_web_mcp",
		WorkspaceID: "ws_1",
		ExpiresAt:   time.Now().Add(time.Hour),
	})
	if err != nil {
		t.Fatalf("Mint: %v", err)
	}
	return store, tm, tok
}

func postMCP(t *testing.T, handler http.Handler, token string, body map[string]any) *httptest.ResponseRecorder {
	t.Helper()
	raw, _ := json.Marshal(body)
	req := httptest.NewRequest(http.MethodPost, "/mcp/mewhub_web", bytes.NewReader(raw))
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rr := httptest.NewRecorder()
	handler.ServeHTTP(rr, req)
	return rr
}

func TestBuiltinWebMCPProtocolAndAuth(t *testing.T) {
	store, tm, tok := seedVaultWithSearch(t, nil)
	proxy := NewProxy(store, tm, "", nil)
	h := proxy.Handler()

	// Unauthorized.
	unauth := postMCP(t, h, "", map[string]any{"jsonrpc": "2.0", "id": 1, "method": "ping"})
	if unauth.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %d", unauth.Code)
	}

	// GET -> 405, DELETE -> 204.
	getReq := httptest.NewRequest(http.MethodGet, "/mcp/mewhub_web", nil)
	getReq.Header.Set("Authorization", "Bearer "+tok)
	getRR := httptest.NewRecorder()
	h.ServeHTTP(getRR, getReq)
	if getRR.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected GET 405, got %d", getRR.Code)
	}

	delReq := httptest.NewRequest(http.MethodDelete, "/mcp/mewhub_web", nil)
	delReq.Header.Set("Authorization", "Bearer "+tok)
	delRR := httptest.NewRecorder()
	h.ServeHTTP(delRR, delReq)
	if delRR.Code != http.StatusNoContent {
		t.Fatalf("expected DELETE 204, got %d", delRR.Code)
	}

	// initialize.
	initRR := postMCP(t, h, tok, map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": "initialize",
		"params": map[string]any{"protocolVersion": "2025-03-26"},
	})
	if initRR.Code != http.StatusOK || !strings.Contains(initRR.Body.String(), `"mewhub_web"`) {
		t.Fatalf("unexpected initialize: %d %s", initRR.Code, initRR.Body.String())
	}

	// notifications/initialized -> 202.
	notifRR := postMCP(t, h, tok, map[string]any{"jsonrpc": "2.0", "method": "notifications/initialized"})
	if notifRR.Code != http.StatusAccepted {
		t.Fatalf("expected 202 for notification, got %d", notifRR.Code)
	}

	// ping.
	pingRR := postMCP(t, h, tok, map[string]any{"jsonrpc": "2.0", "id": 2, "method": "ping"})
	if pingRR.Code != http.StatusOK || !strings.Contains(pingRR.Body.String(), `"result":{}`) {
		t.Fatalf("unexpected ping: %d %s", pingRR.Code, pingRR.Body.String())
	}

	// tools/list returns web_search, web_fetch, academic_search.
	listRR := postMCP(t, h, tok, map[string]any{"jsonrpc": "2.0", "id": 3, "method": "tools/list"})
	body := listRR.Body.String()
	for _, want := range []string{`"web_search"`, `"web_fetch"`, `"academic_search"`} {
		if !strings.Contains(body, want) {
			t.Fatalf("tools/list missing %s: %s", want, body)
		}
	}
}

func TestBuiltinWebMCPSearchFetchAndAcademic(t *testing.T) {
	// DuckDuckGo fallback server.
	ddgSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		_, _ = w.Write([]byte(`<html><body>
			<a class="result__a" href="https://duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fgo">Go Docs</a>
			<a class="result__snippet">Official Go language docs.</a>
		</body></html>`))
	}))
	defer ddgSrv.Close()

	// Tavily search mock server.
	const tavilySecret = "tvly-secret-never-leak-999"
	tavilySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"results":[{"title":"Tavily Hit","url":"https://tavily.example/hit","content":"Result using ` + tavilySecret + `"}]}`))
	}))
	defer tavilySrv.Close()

	// OpenAlex mock (returns empty so auto falls back to arXiv!).
	openAlexSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("search") == "attention" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"results":[{"title":"Attention Is All You Need","publication_year":2017,"doi":"https://doi.org/10.5555/attn","cited_by_count":1000,"authorships":[{"author":{"display_name":"Ashish Vaswani"}}],"primary_location":{"landing_page_url":"https://arxiv.org/abs/1706.03762","pdf_url":"https://arxiv.org/pdf/1706.03762","source":{"display_name":"NeurIPS"}},"abstract_inverted_index":{"Transformers":[0],"rule":[1]}}]}`))
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"results":[]}`))
	}))
	defer openAlexSrv.Close()

	// arXiv Atom XML mock.
	arxivSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/atom+xml")
		_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <id>http://arxiv.org/abs/2501.00001v1</id>
    <title>Sample Arxiv Paper</title>
    <summary>A concise abstract.</summary>
    <published>2025-01-01T00:00:00Z</published>
    <author><name>Jane Doe</name></author>
    <link rel="alternate" href="https://arxiv.org/abs/2501.00001"/>
    <link title="pdf" type="application/pdf" href="https://arxiv.org/pdf/2501.00001"/>
  </entry>
</feed>`))
	}))
	defer arxivSrv.Close()

	// Crossref mock.
	crossrefSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"message":{"items":[{"title":["Crossref Paper"],"container-title":["Journal X"],"DOI":"10.1000/xyz","URL":"https://doi.org/10.1000/xyz","abstract":"<jats:p>Clean text</jats:p>","is-referenced-by-count":42,"author":[{"given":"Bob","family":"Lee"}],"issued":{"date-parts":[[2024]]}}]}}`))
	}))
	defer crossrefSrv.Close()

	// Semantic Scholar mock.
	semSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"data":[{"title":"S2 Paper","year":2023,"venue":"ICML","citationCount":19,"url":"https://s2.example/p","abstract":"S2 abs","authors":[{"name":"Alice"}],"externalIds":{"DOI":"10.2000/s2"},"openAccessPdf":{"url":"https://s2.example/p.pdf"}}]}`))
	}))
	defer semSrv.Close()

	// Fetch target mock.
	fetchSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write([]byte(`<html><head><title>Demo &amp; Page</title><style>body{color:red}</style><script>alert(1)</script></head><body><h1>Hello</h1><p>Readable body text.</p></body></html>`))
	}))
	defer fetchSrv.Close()

	// 1. DuckDuckGo fallback (no search config in vault).
	storeEmpty, tm1, tok1 := seedVaultWithSearch(t, nil)
	p1 := NewProxy(storeEmpty, tm1, "", nil)
	p1.SetWebMCPOptions(WebMCPOptions{
		DuckDuckGoEndpoint: ddgSrv.URL,
		OpenAlexEndpoint:   openAlexSrv.URL,
		ArxivEndpoint:      arxivSrv.URL,
		CrossrefEndpoint:   crossrefSrv.URL,
		SemanticEndpoint:   semSrv.URL,
	})
	ddgRR := postMCP(t, p1.Handler(), tok1, map[string]any{
		"jsonrpc": "2.0", "id": 10, "method": "tools/call",
		"params": map[string]any{"name": "web_search", "arguments": map[string]any{"query": "golang", "max_results": 3}},
	})
	if ddgRR.Code != http.StatusOK || !strings.Contains(ddgRR.Body.String(), "https://example.com/go") || !strings.Contains(ddgRR.Body.String(), "duckduckgo") {
		t.Fatalf("unexpected DDG search response: %d %s", ddgRR.Code, ddgRR.Body.String())
	}

	// 2. SSRF protection blocks loopback & non-HTTP schemes when AllowPrivateFetch=false.
	for _, blocked := range []string{"http://127.0.0.1:8080/secret", "http://localhost/admin", "http://169.254.169.254/latest/meta-data", "file:///etc/passwd", "http://10.0.0.1/"} {
		ssrfRR := postMCP(t, p1.Handler(), tok1, map[string]any{
			"jsonrpc": "2.0", "id": 11, "method": "tools/call",
			"params": map[string]any{"name": "web_fetch", "arguments": map[string]any{"url": blocked}},
		})
		if !strings.Contains(ssrfRR.Body.String(), `"isError":true`) {
			t.Fatalf("expected SSRF block for %q, got %s", blocked, ssrfRR.Body.String())
		}
	}

	// 3. Tavily configured + secret scrubbing + HTML fetch + all academic sources.
	storeTavily, tm2, tok2 := seedVaultWithSearch(t, &vault.SearchEntry{
		ID: "tavily-1", Type: "tavily", URL: tavilySrv.URL, APIKey: tavilySecret, MaxResults: 5,
	})
	p2 := NewProxy(storeTavily, tm2, "", nil)
	p2.SetWebMCPOptions(WebMCPOptions{
		AllowPrivateFetch: true,
		OpenAlexEndpoint:  openAlexSrv.URL,
		ArxivEndpoint:     arxivSrv.URL,
		CrossrefEndpoint:  crossrefSrv.URL,
		SemanticEndpoint:  semSrv.URL,
	})
	tavRR := postMCP(t, p2.Handler(), tok2, map[string]any{
		"jsonrpc": "2.0", "id": 12, "method": "tools/call",
		"params": map[string]any{"name": "web_search", "arguments": map[string]any{"query": "mewhub"}},
	})
	tavBody := tavRR.Body.String()
	if !strings.Contains(tavBody, "Tavily Hit") || strings.Contains(tavBody, tavilySecret) {
		t.Fatalf("expected Tavily result with secret scrubbed, got %s", tavBody)
	}

	fetchRR := postMCP(t, p2.Handler(), tok2, map[string]any{
		"jsonrpc": "2.0", "id": 13, "method": "tools/call",
		"params": map[string]any{"name": "web_fetch", "arguments": map[string]any{"url": fetchSrv.URL, "max_chars": 500}},
	})
	var fetchRPC struct {
		Result struct {
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
			IsError bool `json:"isError"`
		} `json:"result"`
	}
	if err := json.Unmarshal(fetchRR.Body.Bytes(), &fetchRPC); err != nil || fetchRPC.Result.IsError || len(fetchRPC.Result.Content) == 0 {
		t.Fatalf("unexpected web_fetch RPC response: err=%v body=%s", err, fetchRR.Body.String())
	}
	var fetchDoc map[string]any
	if err := json.Unmarshal([]byte(fetchRPC.Result.Content[0].Text), &fetchDoc); err != nil {
		t.Fatalf("unmarshal web_fetch tool json: %v text=%s", err, fetchRPC.Result.Content[0].Text)
	}
	textOut, _ := fetchDoc["text"].(string)
	if fetchDoc["title"] != "Demo & Page" || !strings.Contains(textOut, "Readable body text.") || strings.Contains(textOut, "alert(1)") || strings.Contains(textOut, "color:red") {
		t.Fatalf("unexpected web_fetch stripped output: %+v", fetchDoc)
	}

	// Academic OpenAlex direct.
	oaRR := postMCP(t, p2.Handler(), tok2, map[string]any{
		"jsonrpc": "2.0", "id": 14, "method": "tools/call",
		"params": map[string]any{"name": "academic_search", "arguments": map[string]any{"query": "attention", "source": "openalex"}},
	})
	if !strings.Contains(oaRR.Body.String(), "Attention Is All You Need") || !strings.Contains(oaRR.Body.String(), "Transformers rule") {
		t.Fatalf("unexpected openalex output: %s", oaRR.Body.String())
	}

	// Academic auto fallback from empty OpenAlex -> arXiv.
	autoRR := postMCP(t, p2.Handler(), tok2, map[string]any{
		"jsonrpc": "2.0", "id": 15, "method": "tools/call",
		"params": map[string]any{"name": "academic_search", "arguments": map[string]any{"query": "fallback", "source": "auto"}},
	})
	if !strings.Contains(autoRR.Body.String(), "Sample Arxiv Paper") || !strings.Contains(autoRR.Body.String(), "arxiv") {
		t.Fatalf("unexpected auto->arxiv output: %s", autoRR.Body.String())
	}

	// Crossref & Semantic Scholar.
	crRR := postMCP(t, p2.Handler(), tok2, map[string]any{
		"jsonrpc": "2.0", "id": 16, "method": "tools/call",
		"params": map[string]any{"name": "academic_search", "arguments": map[string]any{"query": "x", "source": "crossref"}},
	})
	if !strings.Contains(crRR.Body.String(), "Crossref Paper") || !strings.Contains(crRR.Body.String(), "Clean text") || strings.Contains(crRR.Body.String(), "jats:p") {
		t.Fatalf("unexpected crossref output: %s", crRR.Body.String())
	}

	s2RR := postMCP(t, p2.Handler(), tok2, map[string]any{
		"jsonrpc": "2.0", "id": 17, "method": "tools/call",
		"params": map[string]any{"name": "academic_search", "arguments": map[string]any{"query": "x", "source": "semantic_scholar"}},
	})
	if !strings.Contains(s2RR.Body.String(), "S2 Paper") || !strings.Contains(s2RR.Body.String(), "10.2000/s2") {
		t.Fatalf("unexpected semantic_scholar output: %s", s2RR.Body.String())
	}
}
