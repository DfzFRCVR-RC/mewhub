package protocol

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

func TestStoreWALBlobOffloadAndDedup(t *testing.T) {
	tmp := t.TempDir()
	st, err := OpenStore(StoreOptions{
		DBPath:       filepath.Join(tmp, "mewhub.db"),
		NodeID:       "ed25519:node1",
		BlobsDir:     filepath.Join(tmp, "blobs"),
		MaxBlobBytes: 1024 * 1024,
	})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer st.Close()

	sess, err := st.CreateSession(Session{WorkspaceID: "ws1", Title: "Fix bug"})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}

	// Small event stays inline.
	ev1, err := st.AppendEvent(sess.SessionID, "trn1", "itm1", EventTurnStarted, map[string]any{"prompt": "hi"})
	if err != nil || ev1.Seq != 1 {
		t.Fatalf("AppendEvent 1: ev=%+v err=%v", ev1, err)
	}

	// >256KB payload is automatically offloaded to blobs/.
	bigText := strings.Repeat("A", 300*1024)
	ev2, err := st.AppendEvent(sess.SessionID, "trn1", "itm2", EventToolCompleted, map[string]any{"output": bigText})
	if err != nil || ev2.Seq != 2 {
		t.Fatalf("AppendEvent 2: ev=%+v err=%v", ev2, err)
	}
	var stub map[string]any
	if err := json.Unmarshal(ev2.Payload, &stub); err != nil {
		t.Fatalf("unmarshal stub: %v", err)
	}
	ref, _ := stub["_blob_ref"].(string)
	if len(ref) != 64 {
		t.Fatalf("expected 64-hex _blob_ref, got %+v", stub)
	}
	blobData, err := st.ReadBlob(ref)
	if err != nil || !strings.Contains(string(blobData), bigText[:100]) {
		t.Fatalf("ReadBlob failed: len=%d err=%v", len(blobData), err)
	}

	// Client dedup stores and retrieves idempotent result.
	if err := st.RecordDedup("msg-uuidv7-1", map[string]any{"turn_id": "trn1"}); err != nil {
		t.Fatalf("RecordDedup: %v", err)
	}
	found, cached, err := st.CheckDedup("msg-uuidv7-1")
	if err != nil || !found || !strings.Contains(string(cached), "trn1") {
		t.Fatalf("CheckDedup: found=%v cached=%s err=%v", found, string(cached), err)
	}
}

func TestHubDeltaCoalescingReplayAndSnapshotReset(t *testing.T) {
	tmp := t.TempDir()
	st, err := OpenStore(StoreOptions{
		DBPath:   filepath.Join(tmp, "hub.db"),
		NodeID:   "ed25519:node1",
		BlobsDir: filepath.Join(tmp, "blobs"),
	})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer st.Close()

	hub := NewHub(st, HubOptions{
		CoalesceWindow: 40 * time.Millisecond,
		CoalesceBytes:  4096,
		ReplayWindow:   5, // small window to test snapshot_reset
	})
	defer hub.Close()

	sess, _ := st.CreateSession(Session{WorkspaceID: "ws1", Title: "Delta test"})

	// Publish 3 rapid small deltas -> should coalesce into 1 persisted event when non-delta arrives!
	_, _ = hub.Publish(sess.SessionID, "t1", "m1", EventMessageDelta, map[string]any{"delta": "Hel"})
	_, _ = hub.Publish(sess.SessionID, "t1", "m1", EventMessageDelta, map[string]any{"delta": "lo "})
	_, _ = hub.Publish(sess.SessionID, "t1", "m1", EventMessageDelta, map[string]any{"delta": "World"})
	// Non-delta forces immediate flush BEFORE persisting message.completed.
	_, err = hub.Publish(sess.SessionID, "t1", "m1", EventMessageCompleted, map[string]any{"text": "Hello World"})
	if err != nil {
		t.Fatalf("Publish completed: %v", err)
	}

	evs, err := st.ListEventsAfter(sess.SessionID, 0, 100)
	if err != nil {
		t.Fatalf("ListEventsAfter: %v", err)
	}
	if len(evs) != 2 {
		t.Fatalf("expected 2 events (1 coalesced delta + 1 completed), got %d", len(evs))
	}
	if evs[0].Type != EventMessageDelta || !strings.Contains(string(evs[0].Payload), "Hello World") {
		t.Fatalf("unexpected coalesced delta: %+v %s", evs[0], string(evs[0].Payload))
	}
	if evs[1].Type != EventMessageCompleted {
		t.Fatalf("expected EventMessageCompleted second, got %s", evs[1].Type)
	}

	// Exact catch-up replay from seq=1 returns only seq=2.
	sub1, err := hub.Subscribe(sess.SessionID, 1)
	if err != nil {
		t.Fatalf("Subscribe seq=1: %v", err)
	}
	defer sub1.Cancel()
	if sub1.SnapshotReset != nil || len(sub1.Replay) != 1 || sub1.Replay[0].Seq != 2 {
		t.Fatalf("expected exact replay of seq 2, got snap=%v replay=%d", sub1.SnapshotReset != nil, len(sub1.Replay))
	}

	// Exceed ReplayWindow=5 -> triggers session.snapshot_reset!
	for i := 0; i < 8; i++ {
		_, _ = hub.Publish(sess.SessionID, "t2", "", EventSystemNotice, map[string]any{"msg": "n"})
	}
	sub2, err := hub.Subscribe(sess.SessionID, 0)
	if err != nil {
		t.Fatalf("Subscribe overflow: %v", err)
	}
	defer sub2.Cancel()
	if sub2.SnapshotReset == nil || sub2.SnapshotReset.Type != EventSessionSnapshotReset {
		t.Fatalf("expected session.snapshot_reset on overflow, got %+v", sub2.SnapshotReset)
	}
}

func TestWSS_SSE_And_RPCFallback(t *testing.T) {
	tmp := t.TempDir()
	st, err := OpenStore(StoreOptions{DBPath: filepath.Join(tmp, "t.db"), NodeID: "ed25519:n1"})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer st.Close()
	hub := NewHub(st, HubOptions{})
	defer hub.Close()

	sess, _ := st.CreateSession(Session{WorkspaceID: "ws1", Title: "Transport test"})
	_, _ = hub.Publish(sess.SessionID, "t1", "", EventTurnStarted, map[string]any{"prompt": "hello"})

	var calls atomic.Int32
	tr := NewTransport(hub, func(ctx context.Context, deviceID string, frame ClientFrame) (any, error) {
		n := calls.Add(1)
		return map[string]any{"echo_method": frame.Method, "call_num": n}, nil
	})

	mux := http.NewServeMux()
	mux.HandleFunc("/api/v1/ws", func(w http.ResponseWriter, r *http.Request) { tr.ServeWS(w, r, "dev1") })
	mux.HandleFunc("/api/v1/events/sse", tr.ServeSSE)
	mux.HandleFunc("/api/v1/rpc", func(w http.ResponseWriter, r *http.Request) { tr.ServeRPC(w, r, "dev1") })
	srv := httptest.NewServer(mux)
	defer srv.Close()

	// 1. Test RPC idempotency with same client_msg_id.
	rpcBody := `{"id":"r1","client_msg_id":"dedup-1","method":"turn.start","params":{"text":"go"}}`
	for i := 0; i < 2; i++ {
		resp, err := http.Post(srv.URL+"/api/v1/rpc", "application/json", bytes.NewBufferString(rpcBody))
		if err != nil || resp.StatusCode != 200 {
			t.Fatalf("RPC %d failed: %v", i, err)
		}
		_ = resp.Body.Close()
	}
	if calls.Load() != 1 {
		t.Fatalf("expected idempotent RPC to invoke handler once, got %d", calls.Load())
	}

	// 2. Test WSS subscribe replay + live event + stream.ack.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/api/v1/ws"
	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("WS dial: %v", err)
	}
	defer conn.CloseNow()

	_ = wsjson.Write(ctx, conn, map[string]any{
		"id":     "sub1",
		"method": "session.subscribe",
		"params": map[string]any{"session_id": sess.SessionID, "last_seq": 0},
	})

	var msg1 map[string]any
	if err := wsjson.Read(ctx, conn, &msg1); err != nil || msg1["type"] != "rpc.result" {
		t.Fatalf("expected subscribe rpc.result, got %+v err=%v", msg1, err)
	}
	var evReplay EventEnvelope
	if err := wsjson.Read(ctx, conn, &evReplay); err != nil || evReplay.Seq != 1 || evReplay.Type != EventTurnStarted {
		t.Fatalf("expected replayed seq 1, got %+v err=%v", evReplay, err)
	}

	// Publish live event seq=2 and read it over WSS.
	_, _ = hub.Publish(sess.SessionID, "t1", "", EventTurnCompleted, map[string]any{"ok": true})
	var evLive EventEnvelope
	if err := wsjson.Read(ctx, conn, &evLive); err != nil || evLive.Seq != 2 || evLive.Type != EventTurnCompleted {
		t.Fatalf("expected live seq 2, got %+v err=%v", evLive, err)
	}

	// Send stream.ack and verify Hub records it.
	_ = wsjson.Write(ctx, conn, map[string]any{
		"id":     "ack1",
		"method": "stream.ack",
		"params": map[string]any{"session_id": sess.SessionID, "seq": 2},
	})
	var ackResp map[string]any
	_ = wsjson.Read(ctx, conn, &ackResp)
	if !hub.IsAcked(sess.SessionID, 2) {
		t.Fatalf("expected Hub.IsAcked(seq=2) == true")
	}

	// 3. Test SSE fallback with Last-Event-ID: <sid>:1 -> must replay only seq=2.
	sseCtx, sseCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer sseCancel()
	sseReq, _ := http.NewRequestWithContext(sseCtx, http.MethodGet, srv.URL+"/api/v1/events/sse?session_id="+sess.SessionID, nil)
	sseReq.Header.Set("Last-Event-ID", sess.SessionID+":1")
	sseResp, err := http.DefaultClient.Do(sseReq)
	if err != nil {
		t.Fatalf("SSE request: %v", err)
	}
	defer sseResp.Body.Close()

	sc := bufio.NewScanner(sseResp.Body)
	var sawID, sawEvent string
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "id: ") {
			sawID = strings.TrimPrefix(line, "id: ")
		}
		if strings.HasPrefix(line, "event: ") {
			sawEvent = strings.TrimPrefix(line, "event: ")
		}
		if strings.HasPrefix(line, "data: ") {
			break
		}
	}
	if sawID != sess.SessionID+":2" || sawEvent != EventTurnCompleted {
		t.Fatalf("SSE Last-Event-ID replay mismatch: id=%q event=%q", sawID, sawEvent)
	}
}
