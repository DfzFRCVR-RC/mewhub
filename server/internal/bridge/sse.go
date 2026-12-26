package bridge

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"

	"github.com/mizaawa/mewhub/server/internal/vault"
)

// sseWriter emits OpenAI Responses SSE events through a secret Scrubber.
type sseWriter struct {
	w        http.ResponseWriter
	flusher  http.Flusher
	scrubber *vault.Scrubber
	seq      int
}

func newSSEWriter(w http.ResponseWriter, scrubber *vault.Scrubber) *sseWriter {
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	return &sseWriter{w: w, flusher: flusher, scrubber: scrubber}
}

func (sw *sseWriter) Emit(eventType string, payload map[string]any) error {
	if payload == nil {
		payload = map[string]any{}
	}
	payload["type"] = eventType
	payload["sequence_number"] = sw.seq
	sw.seq++

	data, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	if sw.scrubber != nil {
		data = sw.scrubber.ScrubBytes(data)
	}
	if _, err := fmt.Fprintf(sw.w, "event: %s\ndata: %s\n\n", eventType, data); err != nil {
		return err
	}
	if sw.flusher != nil {
		sw.flusher.Flush()
	}
	return nil
}

// sseFrame holds a single parsed upstream Server-Sent Event.
type sseFrame struct {
	Event string
	Data  string
}

func readSSEStream(r io.Reader, onFrame func(sseFrame) error) error {
	br := bufio.NewReaderSize(r, 64*1024)
	var eventName string
	var dataLines []string

	flush := func() error {
		if eventName == "" && len(dataLines) == 0 {
			return nil
		}
		frame := sseFrame{
			Event: eventName,
			Data:  strings.Join(dataLines, "\n"),
		}
		eventName = ""
		dataLines = nil
		return onFrame(frame)
	}

	for {
		line, err := br.ReadString('\n')
		if len(line) > 0 {
			line = strings.TrimRight(line, "\r\n")
			if line == "" {
				if ferr := flush(); ferr != nil {
					return ferr
				}
			} else if strings.HasPrefix(line, ":") {
				// SSE comment line; ignore.
			} else if strings.HasPrefix(line, "event:") {
				eventName = strings.TrimSpace(strings.TrimPrefix(line, "event:"))
			} else if strings.HasPrefix(line, "data:") {
				val := strings.TrimPrefix(line, "data:")
				if strings.HasPrefix(val, " ") {
					val = val[1:]
				}
				dataLines = append(dataLines, val)
			}
		}
		if err != nil {
			if err == io.EOF {
				return flush()
			}
			return err
		}
	}
}

// thinkSplitter is a streaming state machine that splits inline <think>...</think>
// tags (common in DeepSeek/Qwen/third-party OpenAI-compatible gateways) into
// separate reasoning and visible text chunks, safely handling tags split across
// arbitrary streaming token boundaries.
type thinkSplitter struct {
	inThink bool
	pending string
}

const (
	openThinkTag  = "<think>"
	closeThinkTag = "</think>"
)

func (ts *thinkSplitter) Feed(chunk string) (reasoning string, text string) {
	if chunk == "" {
		return "", ""
	}
	s := ts.pending + chunk
	ts.pending = ""

	var rBuf, tBuf strings.Builder
	for len(s) > 0 {
		if !ts.inThink {
			idx := strings.Index(s, openThinkTag)
			if idx >= 0 {
				tBuf.WriteString(s[:idx])
				s = s[idx+len(openThinkTag):]
				ts.inThink = true
				continue
			}
			// Check if suffix of s is a partial prefix of "<think>".
			hold := partialTagSuffixLen(s, openThinkTag)
			if hold > 0 {
				tBuf.WriteString(s[:len(s)-hold])
				ts.pending = s[len(s)-hold:]
			} else {
				tBuf.WriteString(s)
			}
			break
		}

		idx := strings.Index(s, closeThinkTag)
		if idx >= 0 {
			rBuf.WriteString(s[:idx])
			s = s[idx+len(closeThinkTag):]
			ts.inThink = false
			continue
		}
		hold := partialTagSuffixLen(s, closeThinkTag)
		if hold > 0 {
			rBuf.WriteString(s[:len(s)-hold])
			ts.pending = s[len(s)-hold:]
		} else {
			rBuf.WriteString(s)
		}
		break
	}
	return rBuf.String(), tBuf.String()
}

func (ts *thinkSplitter) Flush() (reasoning string, text string) {
	rem := ts.pending
	ts.pending = ""
	if rem == "" {
		return "", ""
	}
	if ts.inThink {
		return rem, ""
	}
	return "", rem
}

func partialTagSuffixLen(s, tag string) int {
	maxCheck := len(tag) - 1
	if len(s) < maxCheck {
		maxCheck = len(s)
	}
	for n := maxCheck; n >= 1; n-- {
		if strings.HasSuffix(s, tag[:n]) {
			return n
		}
	}
	return 0
}
