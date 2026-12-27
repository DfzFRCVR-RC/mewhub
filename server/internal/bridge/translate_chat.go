package bridge

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/mizaawa/mewhub/server/internal/vault"
)

func buildChatCompletionsRequest(
	req map[string]any,
	provider vault.ProviderEntry,
	modelCfg *vault.ModelEntry,
) (map[string]any, map[string]bool) {
	out := map[string]any{
		"model": asString(req["model"]),
	}
	stream := asBool(req["stream"], false)
	out["stream"] = stream
	if stream {
		out["stream_options"] = map[string]any{"include_usage": true}
	}

	if v, ok := req["temperature"]; ok {
		out["temperature"] = v
	}
	if v, ok := req["top_p"]; ok {
		out["top_p"] = v
	}
	if v, ok := req["max_output_tokens"]; ok {
		out["max_tokens"] = v
	}
	if reasoning, ok := req["reasoning"].(map[string]any); ok {
		effort := normalizeOutboundReasoningEffort(asString(reasoning["effort"]))
		if effort == "none" {
			delete(out, "reasoning_effort")
		} else if effort != "" {
			out["reasoning_effort"] = effort
		}
	} else if effort := normalizeOutboundReasoningEffort(asString(req["reasoning_effort"])); effort != "" {
		if effort == "none" {
			delete(out, "reasoning_effort")
		} else {
			out["reasoning_effort"] = effort
		}
	}

	messages := make([]map[string]any, 0, 8)
	if inst := strings.TrimSpace(asString(req["instructions"])); inst != "" {
		messages = append(messages, map[string]any{
			"role":    "system",
			"content": inst,
		})
	}

	var pendingReasoning string
	var pendingToolCalls []map[string]any
	flushAssistantToolCalls := func() {
		if len(pendingToolCalls) == 0 {
			return
		}
		msg := map[string]any{
			"role":       "assistant",
			"content":    nil,
			"tool_calls": pendingToolCalls,
		}
		if provider.IncludeHistoryReasoning && pendingReasoning != "" {
			msg["reasoning_content"] = pendingReasoning
			pendingReasoning = ""
		}
		messages = append(messages, msg)
		pendingToolCalls = nil
	}

	items := normalizeInputItems(req["input"])
	for _, item := range items {
		itemType := asString(item["type"])
		role := asString(item["role"])

		switch itemType {
		case "reasoning":
			if provider.IncludeHistoryReasoning {
				if txt := extractReasoningText(item); txt != "" {
					if pendingReasoning != "" {
						pendingReasoning += "\n"
					}
					pendingReasoning += txt
				}
			}
		case "function_call":
			callID := asString(item["call_id"])
			if callID == "" {
				callID = asString(item["id"])
			}
			args := asString(item["arguments"])
			if args == "" {
				args = "{}"
			}
			pendingToolCalls = append(pendingToolCalls, map[string]any{
				"id":   callID,
				"type": "function",
				"function": map[string]any{
					"name":      asString(item["name"]),
					"arguments": args,
				},
			})
		case "custom_tool_call":
			callID := asString(item["call_id"])
			if callID == "" {
				callID = asString(item["id"])
			}
			argsBytes, _ := json.Marshal(map[string]string{"input": asString(item["input"])})
			pendingToolCalls = append(pendingToolCalls, map[string]any{
				"id":   callID,
				"type": "function",
				"function": map[string]any{
					"name":      asString(item["name"]),
					"arguments": string(argsBytes),
				},
			})
		case "function_call_output", "custom_tool_call_output":
			flushAssistantToolCalls()
			callID := asString(item["call_id"])
			messages = append(messages, map[string]any{
				"role":         "tool",
				"tool_call_id": callID,
				"content":      stringifyOutput(item["output"]),
			})
		default:
			if role == "" {
				continue
			}
			flushAssistantToolCalls()
			mappedRole := role
			if mappedRole == "developer" {
				mappedRole = "system"
			}
			msg := map[string]any{
				"role":    mappedRole,
				"content": convertContentToChat(item["content"]),
			}
			if mappedRole == "assistant" && provider.IncludeHistoryReasoning && pendingReasoning != "" {
				msg["reasoning_content"] = pendingReasoning
				pendingReasoning = ""
			}
			messages = append(messages, msg)
		}
	}
	flushAssistantToolCalls()

	out["messages"] = messages

	freeformTools := make(map[string]bool)
	if rawTools, ok := req["tools"].([]any); ok && len(rawTools) > 0 {
		chatTools := make([]map[string]any, 0, len(rawTools))
		for _, rt := range rawTools {
			tm, ok := rt.(map[string]any)
			if !ok {
				continue
			}
			tType := asString(tm["type"])
			if isHostedOpenAITool(tType) {
				continue
			}
			switch tType {
			case "function":
				fn := map[string]any{
					"name": asString(tm["name"]),
				}
				if desc := asString(tm["description"]); desc != "" {
					fn["description"] = desc
				}
				if params, ok := tm["parameters"]; ok && params != nil {
					fn["parameters"] = params
				} else {
					fn["parameters"] = map[string]any{"type": "object", "properties": map[string]any{}}
				}
				if strict, ok := tm["strict"]; ok {
					fn["strict"] = strict
				}
				chatTools = append(chatTools, map[string]any{
					"type":     "function",
					"function": fn,
				})
			case "custom":
				name := asString(tm["name"])
				if name == "" {
					continue
				}
				freeformTools[name] = true
				desc := asString(tm["description"])
				if desc == "" {
					desc = "Freeform tool downgraded to JSON schema function by MewHub bridge"
				}
				chatTools = append(chatTools, map[string]any{
					"type": "function",
					"function": map[string]any{
						"name":        name,
						"description": desc,
						"parameters": map[string]any{
							"type": "object",
							"properties": map[string]any{
								"input": map[string]any{
									"type":        "string",
									"description": "Freeform input payload for the tool",
								},
							},
							"required": []string{"input"},
						},
					},
				})
			}
		}
		if len(chatTools) > 0 {
			out["tools"] = chatTools
		}
	}

	if tc, ok := req["tool_choice"]; ok && tc != nil {
		out["tool_choice"] = translateToolChoiceToChat(tc)
	}

	mergeCustomBodies(out, provider.CustomBodies)
	if modelCfg != nil {
		mergeCustomBodies(out, modelCfg.CustomBodies)
	}
	return out, freeformTools
}

func convertContentToChat(content any) any {
	switch c := content.(type) {
	case string:
		return c
	case []any:
		if len(c) == 1 {
			if m, ok := c[0].(map[string]any); ok {
				t := asString(m["type"])
				if t == "input_text" || t == "output_text" || t == "text" {
					return asString(m["text"])
				}
			}
		}
		parts := make([]map[string]any, 0, len(c))
		for _, item := range c {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			switch asString(m["type"]) {
			case "input_text", "output_text", "text":
				parts = append(parts, map[string]any{
					"type": "text",
					"text": asString(m["text"]),
				})
			case "input_image":
				imgURL := asString(m["image_url"])
				if imgURL == "" {
					if nested, ok := m["image_url"].(map[string]any); ok {
						imgURL = asString(nested["url"])
					}
				}
				if imgURL != "" {
					parts = append(parts, map[string]any{
						"type":      "image_url",
						"image_url": map[string]any{"url": imgURL},
					})
				}
			}
		}
		if len(parts) == 0 {
			return ""
		}
		return parts
	default:
		return ""
	}
}

func translateToolChoiceToChat(tc any) any {
	switch v := tc.(type) {
	case string:
		return v
	case map[string]any:
		t := asString(v["type"])
		if t == "function" || t == "custom" {
			if name := asString(v["name"]); name != "" {
				return map[string]any{
					"type":     "function",
					"function": map[string]any{"name": name},
				}
			}
		}
		return v
	default:
		return tc
	}
}

type chatToolAccum struct {
	itemID     string
	callID     string
	name       string
	args       strings.Builder
	isFreeform bool
	added      bool
	outputIdx  int
}

func (p *Proxy) streamChatToResponses(
	w http.ResponseWriter,
	upstreamBody io.Reader,
	model string,
	freeformTools map[string]bool,
	scrubber *vault.Scrubber,
) (respID string, outputItems []any, usage UsageEvent, err error) {
	sw := newSSEWriter(w, scrubber)
	respID = newID("resp")
	createdAt := time.Now().Unix()

	baseResp := func(status string, out []any, u map[string]any) map[string]any {
		r := map[string]any{
			"id":         respID,
			"object":     "response",
			"created_at": createdAt,
			"model":      model,
			"status":     status,
			"output":     out,
		}
		if u != nil {
			r["usage"] = u
		}
		return r
	}

	_ = sw.Emit("response.created", map[string]any{"response": baseResp("in_progress", []any{}, nil)})
	_ = sw.Emit("response.in_progress", map[string]any{"response": baseResp("in_progress", []any{}, nil)})

	var (
		nextOutputIdx int

		reasoningOpen   bool
		reasoningDone   bool
		reasoningItemID string
		reasoningOutIdx int
		reasoningBuf    strings.Builder

		msgOpen   bool
		msgItemID string
		msgOutIdx int
		msgBuf    strings.Builder

		toolsByIdx = make(map[int]*chatToolAccum)
		toolOrder  []int
		splitter   thinkSplitter
	)

	emitReasoningDelta := func(delta string) {
		if delta == "" {
			return
		}
		if !reasoningOpen {
			reasoningOpen = true
			reasoningItemID = newID("rs")
			reasoningOutIdx = nextOutputIdx
			nextOutputIdx++
			_ = sw.Emit("response.output_item.added", map[string]any{
				"output_index": reasoningOutIdx,
				"item": map[string]any{
					"id":      reasoningItemID,
					"type":    "reasoning",
					"status":  "in_progress",
					"summary": []any{},
				},
			})
		}
		reasoningBuf.WriteString(delta)
		_ = sw.Emit("response.reasoning_summary_text.delta", map[string]any{
			"item_id":       reasoningItemID,
			"output_index":  reasoningOutIdx,
			"summary_index": 0,
			"delta":         delta,
		})
	}

	closeReasoning := func() {
		if !reasoningOpen || reasoningDone {
			return
		}
		reasoningDone = true
		full := reasoningBuf.String()
		_ = sw.Emit("response.reasoning_summary_text.done", map[string]any{
			"item_id":       reasoningItemID,
			"output_index":  reasoningOutIdx,
			"summary_index": 0,
			"text":          full,
		})
		item := map[string]any{
			"id":     reasoningItemID,
			"type":   "reasoning",
			"status": "completed",
			"summary": []map[string]any{
				{"type": "summary_text", "text": full},
			},
		}
		_ = sw.Emit("response.output_item.done", map[string]any{
			"output_index": reasoningOutIdx,
			"item":         item,
		})
		outputItems = append(outputItems, item)
	}

	emitTextDelta := func(delta string) {
		if delta == "" {
			return
		}
		if reasoningOpen && !reasoningDone {
			closeReasoning()
		}
		if !msgOpen {
			msgOpen = true
			msgItemID = newID("msg")
			msgOutIdx = nextOutputIdx
			nextOutputIdx++
			_ = sw.Emit("response.output_item.added", map[string]any{
				"output_index": msgOutIdx,
				"item": map[string]any{
					"id":      msgItemID,
					"type":    "message",
					"status":  "in_progress",
					"role":    "assistant",
					"content": []any{},
				},
			})
			_ = sw.Emit("response.content_part.added", map[string]any{
				"item_id":       msgItemID,
				"output_index":  msgOutIdx,
				"content_index": 0,
				"part":          map[string]any{"type": "output_text", "text": "", "annotations": []any{}},
			})
		}
		msgBuf.WriteString(delta)
		_ = sw.Emit("response.output_text.delta", map[string]any{
			"item_id":       msgItemID,
			"output_index":  msgOutIdx,
			"content_index": 0,
			"delta":         delta,
		})
	}

	err = readSSEStream(upstreamBody, func(frame sseFrame) error {
		data := strings.TrimSpace(frame.Data)
		if data == "" || data == "[DONE]" {
			return nil
		}
		var chunk map[string]any
		if err := json.Unmarshal([]byte(data), &chunk); err != nil {
			return nil
		}

		if u, ok := chunk["usage"].(map[string]any); ok {
			extractChatUsage(u, &usage)
		}

		choices, _ := chunk["choices"].([]any)
		for _, ch := range choices {
			cm, ok := ch.(map[string]any)
			if !ok {
				continue
			}
			delta, ok := cm["delta"].(map[string]any)
			if !ok {
				continue
			}
			if rc := asString(delta["reasoning_content"]); rc != "" {
				emitReasoningDelta(rc)
			} else if rc := asString(delta["reasoning"]); rc != "" {
				emitReasoningDelta(rc)
			}

			if content := asString(delta["content"]); content != "" {
				rPart, tPart := splitter.Feed(content)
				emitReasoningDelta(rPart)
				emitTextDelta(tPart)
			}

			if tcs, ok := delta["tool_calls"].([]any); ok {
				for _, rawTC := range tcs {
					tcm, ok := rawTC.(map[string]any)
					if !ok {
						continue
					}
					idx := int(asInt64(tcm["index"]))
					acc, exists := toolsByIdx[idx]
					if !exists {
						acc = &chatToolAccum{itemID: newID("fc")}
						toolsByIdx[idx] = acc
						toolOrder = append(toolOrder, idx)
					}
					if id := asString(tcm["id"]); id != "" {
						acc.callID = id
					}
					if fn, ok := tcm["function"].(map[string]any); ok {
						if name := asString(fn["name"]); name != "" {
							acc.name += name
							acc.isFreeform = freeformTools[acc.name]
						}
						if !acc.added && acc.name != "" {
							if reasoningOpen && !reasoningDone {
								closeReasoning()
							}
							if acc.callID == "" {
								acc.callID = newID("call")
							}
							acc.added = true
							acc.outputIdx = nextOutputIdx
							nextOutputIdx++
							itemType := "function_call"
							item := map[string]any{
								"id":      acc.itemID,
								"type":    itemType,
								"status":  "in_progress",
								"call_id": acc.callID,
								"name":    acc.name,
							}
							if acc.isFreeform {
								item["type"] = "custom_tool_call"
								item["input"] = ""
							} else {
								item["arguments"] = ""
							}
							_ = sw.Emit("response.output_item.added", map[string]any{
								"output_index": acc.outputIdx,
								"item":         item,
							})
						}
						if argsDelta := asString(fn["arguments"]); argsDelta != "" {
							acc.args.WriteString(argsDelta)
							if acc.added && !acc.isFreeform {
								_ = sw.Emit("response.function_call_arguments.delta", map[string]any{
									"item_id":      acc.itemID,
									"output_index": acc.outputIdx,
									"delta":        argsDelta,
								})
							}
						}
					}
				}
			}
		}
		return nil
	})
	if err != nil {
		return respID, outputItems, usage, err
	}

	// Flush pending <think> tag buffer.
	rTail, tTail := splitter.Flush()
	emitReasoningDelta(rTail)
	emitTextDelta(tTail)
	closeReasoning()

	if msgOpen {
		fullText := msgBuf.String()
		part := map[string]any{"type": "output_text", "text": fullText, "annotations": []any{}}
		_ = sw.Emit("response.output_text.done", map[string]any{
			"item_id":       msgItemID,
			"output_index":  msgOutIdx,
			"content_index": 0,
			"text":          fullText,
		})
		_ = sw.Emit("response.content_part.done", map[string]any{
			"item_id":       msgItemID,
			"output_index":  msgOutIdx,
			"content_index": 0,
			"part":          part,
		})
		msgItem := map[string]any{
			"id":      msgItemID,
			"type":    "message",
			"status":  "completed",
			"role":    "assistant",
			"content": []any{part},
		}
		_ = sw.Emit("response.output_item.done", map[string]any{
			"output_index": msgOutIdx,
			"item":         msgItem,
		})
		outputItems = append(outputItems, msgItem)
	}

	for _, idx := range toolOrder {
		acc := toolsByIdx[idx]
		if !acc.added {
			if acc.callID == "" {
				acc.callID = newID("call")
			}
			acc.added = true
			acc.outputIdx = nextOutputIdx
			nextOutputIdx++
		}
		rawArgs := acc.args.String()
		if acc.isFreeform {
			unwrapped := unwrapFreeformInput(rawArgs)
			_ = sw.Emit("response.custom_tool_call_input.delta", map[string]any{
				"item_id":      acc.itemID,
				"output_index": acc.outputIdx,
				"delta":        unwrapped,
			})
			_ = sw.Emit("response.custom_tool_call_input.done", map[string]any{
				"item_id":      acc.itemID,
				"output_index": acc.outputIdx,
				"input":        unwrapped,
			})
			item := map[string]any{
				"id":      acc.itemID,
				"type":    "custom_tool_call",
				"status":  "completed",
				"call_id": acc.callID,
				"name":    acc.name,
				"input":   unwrapped,
			}
			_ = sw.Emit("response.output_item.done", map[string]any{
				"output_index": acc.outputIdx,
				"item":         item,
			})
			outputItems = append(outputItems, item)
		} else {
			if rawArgs == "" {
				rawArgs = "{}"
			}
			_ = sw.Emit("response.function_call_arguments.done", map[string]any{
				"item_id":      acc.itemID,
				"output_index": acc.outputIdx,
				"arguments":    rawArgs,
			})
			item := map[string]any{
				"id":        acc.itemID,
				"type":      "function_call",
				"status":    "completed",
				"call_id":   acc.callID,
				"name":      acc.name,
				"arguments": rawArgs,
			}
			_ = sw.Emit("response.output_item.done", map[string]any{
				"output_index": acc.outputIdx,
				"item":         item,
			})
			outputItems = append(outputItems, item)
		}
	}

	usageObj := formatResponsesUsage(usage)
	_ = sw.Emit("response.completed", map[string]any{
		"response": baseResp("completed", outputItems, usageObj),
	})
	return respID, outputItems, usage, nil
}

func (p *Proxy) nonStreamChatToResponses(
	w http.ResponseWriter,
	rawBody []byte,
	model string,
	freeformTools map[string]bool,
	scrubber *vault.Scrubber,
) (respID string, outputItems []any, usage UsageEvent, err error) {
	var parsed map[string]any
	if err := json.Unmarshal(rawBody, &parsed); err != nil {
		return "", nil, usage, fmt.Errorf("decode chat response: %w", err)
	}
	if u, ok := parsed["usage"].(map[string]any); ok {
		extractChatUsage(u, &usage)
	}

	respID = newID("resp")
	outputItems = []any{}
	choices, _ := parsed["choices"].([]any)
	if len(choices) > 0 {
		if cm, ok := choices[0].(map[string]any); ok {
			if msg, ok := cm["message"].(map[string]any); ok {
				var splitter thinkSplitter
				var reasonBuf, textBuf strings.Builder
				if rc := asString(msg["reasoning_content"]); rc != "" {
					reasonBuf.WriteString(rc)
				} else if rc := asString(msg["reasoning"]); rc != "" {
					reasonBuf.WriteString(rc)
				}
				if c := asString(msg["content"]); c != "" {
					r1, t1 := splitter.Feed(c)
					r2, t2 := splitter.Flush()
					reasonBuf.WriteString(r1)
					reasonBuf.WriteString(r2)
					textBuf.WriteString(t1)
					textBuf.WriteString(t2)
				}
				if reasonBuf.Len() > 0 {
					outputItems = append(outputItems, map[string]any{
						"id":     newID("rs"),
						"type":   "reasoning",
						"status": "completed",
						"summary": []map[string]any{
							{"type": "summary_text", "text": reasonBuf.String()},
						},
					})
				}
				if textBuf.Len() > 0 {
					outputItems = append(outputItems, map[string]any{
						"id":     newID("msg"),
						"type":   "message",
						"status": "completed",
						"role":   "assistant",
						"content": []map[string]any{
							{"type": "output_text", "text": textBuf.String(), "annotations": []any{}},
						},
					})
				}
				if tcs, ok := msg["tool_calls"].([]any); ok {
					for _, rtc := range tcs {
						tcm, ok := rtc.(map[string]any)
						if !ok {
							continue
						}
						fn, _ := tcm["function"].(map[string]any)
						name := asString(fn["name"])
						args := asString(fn["arguments"])
						callID := asString(tcm["id"])
						if callID == "" {
							callID = newID("call")
						}
						if freeformTools[name] {
							outputItems = append(outputItems, map[string]any{
								"id":      newID("fc"),
								"type":    "custom_tool_call",
								"status":  "completed",
								"call_id": callID,
								"name":    name,
								"input":   unwrapFreeformInput(args),
							})
						} else {
							outputItems = append(outputItems, map[string]any{
								"id":        newID("fc"),
								"type":      "function_call",
								"status":    "completed",
								"call_id":   callID,
								"name":      name,
								"arguments": args,
							})
						}
					}
				}
			}
		}
	}

	respObj := map[string]any{
		"id":         respID,
		"object":     "response",
		"created_at": time.Now().Unix(),
		"model":      model,
		"status":     "completed",
		"output":     outputItems,
		"usage":      formatResponsesUsage(usage),
	}
	writeScrubbedJSON(w, http.StatusOK, respObj, scrubber)
	return respID, outputItems, usage, nil
}

func extractChatUsage(u map[string]any, dst *UsageEvent) {
	if v := asInt64(u["prompt_tokens"]); v > 0 {
		dst.InputTokens = v
	}
	if v := asInt64(u["completion_tokens"]); v > 0 {
		dst.OutputTokens = v
	}
	if details, ok := u["prompt_tokens_details"].(map[string]any); ok {
		if c := asInt64(details["cached_tokens"]); c > 0 {
			dst.CachedTokens = c
		}
	}
	if details, ok := u["completion_tokens_details"].(map[string]any); ok {
		if r := asInt64(details["reasoning_tokens"]); r > 0 {
			dst.ReasoningTokens = r
		}
	}
}

func unwrapFreeformInput(rawArgs string) string {
	trimmed := strings.TrimSpace(rawArgs)
	if trimmed == "" {
		return ""
	}
	var obj map[string]any
	if err := json.Unmarshal([]byte(trimmed), &obj); err == nil {
		if s, ok := obj["input"].(string); ok {
			return s
		}
	}
	return rawArgs
}

func formatResponsesUsage(u UsageEvent) map[string]any {
	return map[string]any{
		"input_tokens": u.InputTokens,
		"input_tokens_details": map[string]any{
			"cached_tokens": u.CachedTokens,
		},
		"output_tokens": u.OutputTokens,
		"output_tokens_details": map[string]any{
			"reasoning_tokens": u.ReasoningTokens,
		},
		"total_tokens": u.InputTokens + u.OutputTokens,
	}
}

func writeScrubbedJSON(w http.ResponseWriter, status int, payload any, scrubber *vault.Scrubber) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(payload)
	raw := buf.Bytes()
	if scrubber != nil {
		raw = scrubber.ScrubBytes(raw)
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_, _ = w.Write(raw)
}
