package vault

import (
	"bytes"
	"encoding/base64"
	"net/url"
	"sort"
	"strings"
	"sync"
)

var redactedBytes = []byte("[REDACTED]")

// Scrubber strips secrets (plus their Base64, URL-encoded, and JSON \/-escaped
// variants) from byte streams while retaining a maxKeyLen-1 sliding tail buffer
// so secrets split across TCP/SSE chunk boundaries never leak.
type Scrubber struct {
	mu        sync.Mutex
	patterns  [][]byte
	maxKeyLen int
	tail      []byte
}

// NewScrubber compiles a streaming Scrubber covering every non-empty secret in
// raw, Base64, URL-encoded, and JSON \/-escaped forms.
func NewScrubber(secrets []string) *Scrubber {
	seen := make(map[string]struct{})
	addVariant := func(v string) {
		if len(v) < minScrubSecretLen {
			return
		}
		seen[v] = struct{}{}
	}

	for _, raw := range secrets {
		s := strings.TrimSpace(raw)
		if len(s) < minScrubSecretLen {
			continue
		}
		addVariant(s)
		addVariant(base64.StdEncoding.EncodeToString([]byte(s)))
		addVariant(base64.RawStdEncoding.EncodeToString([]byte(s)))
		addVariant(base64.URLEncoding.EncodeToString([]byte(s)))
		addVariant(base64.RawURLEncoding.EncodeToString([]byte(s)))
		addVariant(url.QueryEscape(s))
		addVariant(url.PathEscape(s))
		if strings.Contains(s, "/") {
			addVariant(strings.ReplaceAll(s, "/", `\/`))
		}
		if strings.ContainsAny(s, `<>&`) {
			jsonEsc := strings.NewReplacer("<", `\u003c`, ">", `\u003e`, "&", `\u0026`).Replace(s)
			addVariant(jsonEsc)
		}
	}

	patterns := make([][]byte, 0, len(seen))
	maxLen := 0
	for v := range seen {
		b := []byte(v)
		patterns = append(patterns, b)
		if len(b) > maxLen {
			maxLen = len(b)
		}
	}
	// Longest patterns first to prevent partial prefix redaction leaving tail fragments.
	sort.Slice(patterns, func(i, j int) bool {
		if len(patterns[i]) != len(patterns[j]) {
			return len(patterns[i]) > len(patterns[j])
		}
		return bytes.Compare(patterns[i], patterns[j]) < 0
	})

	return &Scrubber{
		patterns:  patterns,
		maxKeyLen: maxLen,
	}
}

// ScrubChunk processes the next streaming chunk, redacts any matched secrets,
// retains at most maxKeyLen-1 bytes in the sliding tail buffer, and returns the
// safe prefix ready to flush downstream.
func (sc *Scrubber) ScrubChunk(chunk []byte) []byte {
	sc.mu.Lock()
	defer sc.mu.Unlock()

	if len(sc.patterns) == 0 || sc.maxKeyLen <= 1 {
		out := make([]byte, len(chunk))
		copy(out, chunk)
		return out
	}

	if len(chunk) > 0 {
		sc.tail = append(sc.tail, chunk...)
	}
	sc.tail = sc.replaceAll(sc.tail)

	keep := sc.maxKeyLen - 1
	if len(sc.tail) <= keep {
		return nil
	}

	emitLen := len(sc.tail) - keep
	out := make([]byte, emitLen)
	copy(out, sc.tail[:emitLen])

	rem := make([]byte, keep)
	copy(rem, sc.tail[emitLen:])
	sc.tail = rem
	return out
}

// Flush scrubs and returns any bytes remaining in the sliding tail buffer and
// resets the buffer.
func (sc *Scrubber) Flush() []byte {
	sc.mu.Lock()
	defer sc.mu.Unlock()

	if len(sc.tail) == 0 {
		return nil
	}
	out := sc.replaceAll(sc.tail)
	sc.tail = nil
	return out
}

// ScrubBytes statelessly redacts all configured secret variants in data without
// disturbing the streaming tail buffer.
func (sc *Scrubber) ScrubBytes(data []byte) []byte {
	if len(sc.patterns) == 0 || len(data) == 0 {
		out := make([]byte, len(data))
		copy(out, data)
		return out
	}
	buf := make([]byte, len(data))
	copy(buf, data)
	return sc.replaceAll(buf)
}

func (sc *Scrubber) replaceAll(data []byte) []byte {
	cur := data
	for _, pat := range sc.patterns {
		if bytes.Contains(cur, pat) {
			cur = bytes.ReplaceAll(cur, pat, redactedBytes)
		}
	}
	return cur
}
