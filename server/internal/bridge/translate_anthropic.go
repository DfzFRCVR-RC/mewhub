package bridge

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/mizaawa/mewhub/server/internal/vault"
)

const anthropicAPIVersion = "2023-06-01"

func buildAnthropicRequest(
	req map[string]any,
	provider vault.ProviderEntry,
	modelCfg *vault.ModelEntry,
	keyDomain string,
) (map[string]any, map[string]bool) {
	model := asString(req["model"])
	maxTokens := asInt64(req["max_output_tokens"])
	if maxTokens <= 0 {
		maxTokens = 8192
	}

	out := map[string]any{
		"model":      model,
		"max_tokens": maxTokens,
		"stream":     asBool(req["stream"], false),
	}
	if v, ok := req["temperature"]; ok {
		out["temperature"] = v
	}
	if v, ok := req["top_p"]; ok {
		out["top_p"] = v
	}

	if reasoning, ok := req["reasoning"].(map[string]any); ok {
		budget := effortToAnthropicBudget(asString(reasoning["effort"]))
		if budget > 0 {
			if maxTokens <= budget {
				maxTokens = budget + 4096
				out["max_tokens"] = maxTokens
			}
			out["thinking"] = map[string]any{
				"type":          "enabled",
				"budget_tokens": budget,
			}
			// Anthropic forbids temperature != 1 when extended thinking is enabled.
			delete(out, "temperature")
		}
	}

	systemBlocks := make([]map[string]any, 0, 2)
	if inst := strings.TrimSpace(asString(req["instructions"])); inst != "" {
		systemBlocks = append(systemBlocks, map[string]any{
			"type": "text",
			"text": inst,
		})
	}

	// Build strictly alternating user / assistant messages by merging consecutive
	// turns of the same role.
	messages := make([]map[string]any, 0, 8)
	appendBlock := func(role string, block map[string]any) {
		if len(messages) > 0 && asString(messages[len(messages)-1]["role"]) == role {
			blocks := messages[len(messages)-1]["content"].([]map[string]any)
			messages[len(messages)-1]["content"] = append(blocks, block)
			return
		}
		messages = append(messages, map[string]any{
			"role":    role,
			"content": []map[string]any{block},
		})
	}

	items := normalizeInputItems(req["input"])
	for _, item := range items {
		itemType := asString(item["type"])
		role := asString(item["role"])

		switch itemType {
		case "reasoning":
			enc := asString(item["encrypted_content"])
			if sig, redacted, ok := unwrapSignatureEnvelope(enc, "anthropic", model, keyDomain); ok {
				if redacted {
					appendBlock("assistant", map[string]any{
						"type": "redacted_thinking",
						"data": sig,
					})
				} else if txt := extractReasoningText(item); txt != "" {
					appendBlock("assistant", map[string]any{
						"type":      "thinking",
						"thinking":  txt,
						"signature": sig,
					})
				}
			}
			// Cross-family or mismatched key-domain reasoning is intentionally
			// omitted rather than sending an invalid signature that triggers 400.

		case "function_call":
			callID := asString(item["call_id"])
			if callID == "" {
				callID = asString(item["id"])
			}
			inputObj := parseJSONObjectOrEmpty(asString(item["arguments"]))
			appendBlock("assistant", map[string]any{
				"type":  "tool_use",
				"id":    callID,
				"name":  asString(item["name"]),
				"input": inputObj,
			})

		case "custom_tool_call":
			callID := asString(item["call_id"])
			if callID == "" {
				callID = asString(item["id"])
			}
			appendBlock("assistant", map[string]any{
				"type":  "tool_use",
				"id":    callID,
				"name":  asString(item["name"]),
				"input": map[string]any{"input": asString(item["input"])},
			})

		case "function_call_output", "custom_tool_call_output":
			callID := asString(item["call_id"])
			appendBlock("user", map[string]any{
				"type":        "tool_result",
				"tool_use_id": callID,
				"content":     stringifyOutput(item["output"]),
			})

		default:
			if role == "system" || role == "developer" {
				if txt := extractPlainText(item["content"]); txt != "" {
					systemBlocks = append(systemBlocks, map[string]any{
						"type": "text",
						"text": txt,
					})
				}
				continue
			}
			if role != "user" && role != "assistant" {
				continue
			}
			for _, blk := range convertContentToAnthropic(item["content"]) {
				appendBlock(role, blk)
			}
		}
	}

	// Anthropic requires the first message to be a user turn.
	if len(messages) == 0 || asString(messages[0]["role"]) != "user" {
		messages = append([]map[string]any{{
			"role":    "user",
			"content": []map[string]any{{"type": "text", "text": "Continue."}},
		}}, messages...)
	}

	freeformTools := make(map[string]bool)
	var anthropicTools []map[string]any
	if rawTools, ok := req["tools"].([]any); ok && len(rawTools) > 0 {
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
				schema := tm["parameters"]
				if schema == nil {
					schema = map[string]any{"type": "object", "properties": map[string]any{}}
				}
				tool := map[string]any{
					"name":         asString(tm["name"]),
					"input_schema": schema,
				}
				if desc := asString(tm["description"]); desc != "" {
					tool["description"] = desc
				}
				anthropicTools = append(anthropicTools, tool)
			case "custom":
				name := asString(tm["name"])
				if name == "" {
					continue
				}
				freeformTools[name] = true
				desc := asString(tm["description"])
				if desc == "" {
					desc = "Freeform tool downgraded to JSON schema input by MewHub bridge"
				}
				anthropicTools = append(anthropicTools, map[string]any{
					"name":        name,
					"description": desc,
					"input_schema": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"input": map[string]any{"type": "string"},
						},
						"required": []string{"input"},
					},
				})
			}
		}
	}

	// Apply Anthropic promptCaching ephemeral breakpoints on system, last tool,
	// and latest user turn.
	if provider.PromptCaching {
		if len(systemBlocks) > 0 {
			systemBlocks[len(systemBlocks)-1]["cache_control"] = map[string]any{"type": "ephemeral"}
		}
		if len(anthropicTools) > 0 {
			anthropicTools[len(anthropicTools)-1]["cache_control"] = map[string]any{"type": "ephemeral"}
		}
		for i := len(messages) - 1; i >= 0; i-- {
			if asString(messages[i]["role"]) == "user" {
				blocks := messages[i]["content"].([]map[string]any)
				if len(blocks) > 0 {
					blocks[len(blocks)-1]["cache_control"] = map[string]any{"type": "ephemeral"}
				}
				break
			}
		}
	}

	if len(systemBlocks) > 0 {
		out["system"] = systemBlocks
	}
	if len(anthropicTools) > 0 {
		out["tools"] = anthropicTools
	}
	if tc, ok := req["tool_choice"]; ok && tc != nil {
		switch v := tc.(type) {
		case string:
			switch strings.ToLower(strings.TrimSpace(v)) {
			case "auto":
				if len(anthropicTools) > 0 {
					out["tool_choice"] = map[string]any{"type": "auto"}
				}
			case "required":
				if len(anthropicTools) > 0 {
					out["tool_choice"] = map[string]any{"type": "any"}
				}
			case "none":
				out["tool_choice"] = map[string]any{"type": "none"}
			}
		case map[string]any:
			if t := strings.ToLower(strings.TrimSpace(asString(v["type"]))); t == "function" || t == "custom" {
				if name := asString(v["name"]); name != "" && len(anthropicTools) > 0 {
					out["tool_choice"] = map[string]any{"type": "tool", "name": name}
				}
			}
		}
	}
	out["messages"] = messages

	mergeCustomBodies(out, provider.CustomBodies)
	if modelCfg != nil {
		mergeCustomBodies(out, modelCfg.CustomBodies)
	}
	return out, freeformTools
}

func convertContentToAnthropic(content any) []map[string]any {
	switch c := content.(type) {
	case string:
		if c == "" {
			return nil
		}
		return []map[string]any{{"type": "text", "text": c}}
	case []any:
		blocks := make([]map[string]any, 0, len(c))
		for _, raw := range c {
			m, ok := raw.(map[string]any)
			if !ok {
				continue
			}
			switch asString(m["type"]) {
			case "input_text", "output_text", "text":
				if txt := asString(m["text"]); txt != "" {
					blocks = append(blocks, map[string]any{"type": "text", "text": txt})
				}
			case "input_image":
				imgURL := asString(m["image_url"])
				if imgURL == "" {
					if nested, ok := m["image_url"].(map[string]any); ok {
						imgURL = asString(nested["url"])
					}
				}
				if strings.HasPrefix(imgURL, "data:") {
					if mt, b64, ok := parseDataURI(imgURL); ok {
						blocks = append(blocks, map[string]any{
							"type": "image",
							"source": map[string]any{
								"type":       "base64",
								"media_type": mt,
								"data":       b64,
							},
						})
					}
				} else if imgURL != "" {
					blocks = append(blocks, map[string]any{
						"type": "image",
						"source": map[string]any{
							"type": "url",
							"url":  imgURL,
						},
					})
				}
			}
		}
		return blocks
	default:
		return nil
	}
}

type anthropicBlockState struct {
	blockType  string // "thinking", "redacted_thinking", "text", "tool_use"
	itemID     string
	callID     string
	name       string
	isFreeform bool
	outputIdx  int
	textBuf    strings.Builder
	sigBuf     strings.Builder
	redacted   string
	argsBuf    strings.Builder
}

func (p *Proxy) streamAnthropicToResponses(
	w http.ResponseWriter,
	upstreamBody io.Reader,
	model string,
	keyDomain string,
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

	blocks := make(map[int]*anthropicBlockState)
	nextOutputIdx := 0

	err = readSSEStream(upstreamBody, func(frame sseFrame) error {
		data := strings.TrimSpace(frame.Data)
		if data == "" {
			return nil
		}
		var ev map[string]any
		if err := json.Unmarshal([]byte(data), &ev); err != nil {
			return nil
		}
		evType := asString(ev["type"])
		if evType == "" {
			evType = frame.Event
		}

		switch evType {
		case "message_start":
			if msg, ok := ev["message"].(map[string]any); ok {
				if u, ok := msg["usage"].(map[string]any); ok {
					extractAnthropicUsage(u, &usage)
				}
			}
		case "content_block_start":
			idx := int(asInt64(ev["index"]))
			cb, _ := ev["content_block"].(map[string]any)
			bt := asString(cb["type"])
			st := &anthropicBlockState{
				blockType: bt,
				outputIdx: nextOutputIdx,
			}
			nextOutputIdx++
			blocks[idx] = st

			switch bt {
			case "thinking", "redacted_thinking":
				st.itemID = newID("rs")
				if bt == "redacted_thinking" {
					st.redacted = asString(cb["data"])
				}
				_ = sw.Emit("response.output_item.added", map[string]any{
					"output_index": st.outputIdx,
					"item": map[string]any{
						"id":      st.itemID,
						"type":    "reasoning",
						"status":  "in_progress",
						"summary": []any{},
					},
				})
			case "text":
				st.itemID = newID("msg")
				_ = sw.Emit("response.output_item.added", map[string]any{
					"output_index": st.outputIdx,
					"item": map[string]any{
						"id":      st.itemID,
						"type":    "message",
						"status":  "in_progress",
						"role":    "assistant",
						"content": []any{},
					},
				})
				_ = sw.Emit("response.content_part.added", map[string]any{
					"item_id":       st.itemID,
					"output_index":  st.outputIdx,
					"content_index": 0,
					"part":          map[string]any{"type": "output_text", "text": "", "annotations": []any{}},
				})
			case "tool_use":
				st.itemID = newID("fc")
				st.callID = asString(cb["id"])
				if st.callID == "" {
					st.callID = newID("call")
				}
				st.name = asString(cb["name"])
				st.isFreeform = freeformTools[st.name]
				item := map[string]any{
					"id":      st.itemID,
					"type":    "function_call",
					"status":  "in_progress",
					"call_id": st.callID,
					"name":    st.name,
				}
				if st.isFreeform {
					item["type"] = "custom_tool_call"
					item["input"] = ""
				} else {
					item["arguments"] = ""
				}
				_ = sw.Emit("response.output_item.added", map[string]any{
					"output_index": st.outputIdx,
					"item":         item,
				})
			}

		case "content_block_delta":
			idx := int(asInt64(ev["index"]))
			st := blocks[idx]
			if st == nil {
				return nil
			}
			delta, _ := ev["delta"].(map[string]any)
			switch asString(delta["type"]) {
			case "thinking_delta":
				if chunk := asString(delta["thinking"]); chunk != "" {
					st.textBuf.WriteString(chunk)
					_ = sw.Emit("response.reasoning_summary_text.delta", map[string]any{
						"item_id":       st.itemID,
						"output_index":  st.outputIdx,
						"summary_index": 0,
						"delta":         chunk,
					})
				}
			case "signature_delta":
				st.sigBuf.WriteString(asString(delta["signature"]))
			case "text_delta":
				if chunk := asString(delta["text"]); chunk != "" {
					st.textBuf.WriteString(chunk)
					_ = sw.Emit("response.output_text.delta", map[string]any{
						"item_id":       st.itemID,
						"output_index":  st.outputIdx,
						"content_index": 0,
						"delta":         chunk,
					})
				}
			case "input_json_delta":
				if chunk := asString(delta["partial_json"]); chunk != "" {
					st.argsBuf.WriteString(chunk)
					if !st.isFreeform {
						_ = sw.Emit("response.function_call_arguments.delta", map[string]any{
							"item_id":      st.itemID,
							"output_index": st.outputIdx,
							"delta":        chunk,
						})
					}
				}
			}

		case "content_block_stop":
			idx := int(asInt64(ev["index"]))
			st := blocks[idx]
			if st == nil {
				return nil
			}
			switch st.blockType {
			case "thinking", "redacted_thinking":
				full := st.textBuf.String()
				if full != "" {
					_ = sw.Emit("response.reasoning_summary_text.done", map[string]any{
						"item_id":       st.itemID,
						"output_index":  st.outputIdx,
						"summary_index": 0,
						"text":          full,
					})
				}
				item := map[string]any{
					"id":      st.itemID,
					"type":    "reasoning",
					"status":  "completed",
					"summary": []map[string]any{{"type": "summary_text", "text": full}},
				}
				if st.blockType == "redacted_thinking" && st.redacted != "" {
					item["encrypted_content"] = wrapSignatureEnvelope("anthropic", model, keyDomain, st.redacted, true)
				} else if sig := st.sigBuf.String(); sig != "" {
					item["encrypted_content"] = wrapSignatureEnvelope("anthropic", model, keyDomain, sig, false)
				}
				_ = sw.Emit("response.output_item.done", map[string]any{
					"output_index": st.outputIdx,
					"item":         item,
				})
				outputItems = append(outputItems, item)

			case "text":
				full := st.textBuf.String()
				part := map[string]any{"type": "output_text", "text": full, "annotations": []any{}}
				_ = sw.Emit("response.output_text.done", map[string]any{
					"item_id":       st.itemID,
					"output_index":  st.outputIdx,
					"content_index": 0,
					"text":          full,
				})
				_ = sw.Emit("response.content_part.done", map[string]any{
					"item_id":       st.itemID,
					"output_index":  st.outputIdx,
					"content_index": 0,
					"part":          part,
				})
				item := map[string]any{
					"id":      st.itemID,
					"type":    "message",
					"status":  "completed",
					"role":    "assistant",
					"content": []any{part},
				}
				_ = sw.Emit("response.output_item.done", map[string]any{
					"output_index": st.outputIdx,
					"item":         item,
				})
				outputItems = append(outputItems, item)

			case "tool_use":
				rawArgs := st.argsBuf.String()
				if rawArgs == "" {
					rawArgs = "{}"
				}
				if st.isFreeform {
					unwrapped := unwrapFreeformInput(rawArgs)
					_ = sw.Emit("response.custom_tool_call_input.delta", map[string]any{
						"item_id":      st.itemID,
						"output_index": st.outputIdx,
						"delta":        unwrapped,
					})
					_ = sw.Emit("response.custom_tool_call_input.done", map[string]any{
						"item_id":      st.itemID,
						"output_index": st.outputIdx,
						"input":        unwrapped,
					})
					item := map[string]any{
						"id":      st.itemID,
						"type":    "custom_tool_call",
						"status":  "completed",
						"call_id": st.callID,
						"name":    st.name,
						"input":   unwrapped,
					}
					_ = sw.Emit("response.output_item.done", map[string]any{
						"output_index": st.outputIdx,
						"item":         item,
					})
					outputItems = append(outputItems, item)
				} else {
					_ = sw.Emit("response.function_call_arguments.done", map[string]any{
						"item_id":      st.itemID,
						"output_index": st.outputIdx,
						"arguments":    rawArgs,
					})
					item := map[string]any{
						"id":        st.itemID,
						"type":      "function_call",
						"status":    "completed",
						"call_id":   st.callID,
						"name":      st.name,
						"arguments": rawArgs,
					}
					_ = sw.Emit("response.output_item.done", map[string]any{
						"output_index": st.outputIdx,
						"item":         item,
					})
					outputItems = append(outputItems, item)
				}
			}

		case "message_delta":
			if u, ok := ev["usage"].(map[string]any); ok {
				extractAnthropicUsage(u, &usage)
			}
		}
		return nil
	})
	if err != nil {
		return respID, outputItems, usage, err
	}

	_ = sw.Emit("response.completed", map[string]any{
		"response": baseResp("completed", outputItems, formatResponsesUsage(usage)),
	})
	return respID, outputItems, usage, nil
}

func (p *Proxy) nonStreamAnthropicToResponses(
	w http.ResponseWriter,
	rawBody []byte,
	model string,
	keyDomain string,
	freeformTools map[string]bool,
	scrubber *vault.Scrubber,
) (respID string, outputItems []any, usage UsageEvent, err error) {
	var parsed map[string]any
	if err := json.Unmarshal(rawBody, &parsed); err != nil {
		return "", nil, usage, fmt.Errorf("decode anthropic response: %w", err)
	}
	if u, ok := parsed["usage"].(map[string]any); ok {
		extractAnthropicUsage(u, &usage)
	}
	respID = newID("resp")
	outputItems = []any{}

	content, _ := parsed["content"].([]any)
	for _, raw := range content {
		blk, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		switch asString(blk["type"]) {
		case "thinking":
			item := map[string]any{
				"id":      newID("rs"),
				"type":    "reasoning",
				"status":  "completed",
				"summary": []map[string]any{{"type": "summary_text", "text": asString(blk["thinking"])}},
			}
			if sig := asString(blk["signature"]); sig != "" {
				item["encrypted_content"] = wrapSignatureEnvelope("anthropic", model, keyDomain, sig, false)
			}
			outputItems = append(outputItems, item)
		case "redacted_thinking":
			item := map[string]any{
				"id":                newID("rs"),
				"type":              "reasoning",
				"status":            "completed",
				"summary":           []map[string]any{},
				"encrypted_content": wrapSignatureEnvelope("anthropic", model, keyDomain, asString(blk["data"]), true),
			}
			outputItems = append(outputItems, item)
		case "text":
			outputItems = append(outputItems, map[string]any{
				"id":     newID("msg"),
				"type":   "message",
				"status": "completed",
				"role":   "assistant",
				"content": []map[string]any{
					{"type": "output_text", "text": asString(blk["text"]), "annotations": []any{}},
				},
			})
		case "tool_use":
			name := asString(blk["name"])
			callID := asString(blk["id"])
			if callID == "" {
				callID = newID("call")
			}
			argsBytes, _ := json.Marshal(blk["input"])
			if freeformTools[name] {
				outputItems = append(outputItems, map[string]any{
					"id":      newID("fc"),
					"type":    "custom_tool_call",
					"status":  "completed",
					"call_id": callID,
					"name":    name,
					"input":   unwrapFreeformInput(string(argsBytes)),
				})
			} else {
				outputItems = append(outputItems, map[string]any{
					"id":        newID("fc"),
					"type":      "function_call",
					"status":    "completed",
					"call_id":   callID,
					"name":      name,
					"arguments": string(argsBytes),
				})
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

func extractAnthropicUsage(u map[string]any, dst *UsageEvent) {
	in := asInt64(u["input_tokens"])
	cacheRead := asInt64(u["cache_read_input_tokens"])
	cacheCreate := asInt64(u["cache_creation_input_tokens"])
	if in > 0 || cacheRead > 0 || cacheCreate > 0 {
		dst.InputTokens = in + cacheRead + cacheCreate
		dst.CachedTokens = cacheRead
	}
	if out := asInt64(u["output_tokens"]); out > 0 {
		dst.OutputTokens = out
	}
}

func effortToAnthropicBudget(effort string) int64 {
	switch normalizeReasoningEffort(effort) {
	case "none":
		return 0
	case "minimal":
		return 1024
	case "low":
		return 2048
	case "medium":
		return 6144
	case "high":
		return 16384
	case "xhigh":
		return 28672
	case "max":
		return 32768
	default:
		return 0
	}
}
