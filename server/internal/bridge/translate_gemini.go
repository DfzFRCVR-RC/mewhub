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

// sanitizeGeminiSchema recursively strips JSON Schema keywords rejected by
// Google Gemini / Vertex function declarations ($schema, additionalProperties,
// strict, const, etc.) and normalizes nullable type unions.
func sanitizeGeminiSchema(v any) any {
	switch cur := v.(type) {
	case map[string]any:
		out := make(map[string]any, len(cur))
		for k, val := range cur {
			switch k {
			case "$schema", "$id", "$ref", "$defs", "definitions", "$comment",
				"additionalProperties", "strict", "default", "examples",
				"exclusiveMinimum", "exclusiveMaximum", "propertyNames",
				"patternProperties", "minProperties", "maxProperties":
				continue
			case "const":
				out["enum"] = []any{val}
			case "type":
				if arr, ok := val.([]any); ok {
					var primary string
					nullable := false
					for _, elem := range arr {
						s := asString(elem)
						if s == "null" {
							nullable = true
						} else if primary == "" && s != "" {
							primary = s
						}
					}
					if primary != "" {
						out["type"] = primary
					} else {
						out["type"] = "string"
					}
					if nullable {
						out["nullable"] = true
					}
				} else {
					out["type"] = val
				}
			case "properties":
				if props, ok := val.(map[string]any); ok {
					cleanProps := make(map[string]any, len(props))
					for pk, pv := range props {
						cleanProps[pk] = sanitizeGeminiSchema(pv)
					}
					out["properties"] = cleanProps
				}
			case "items":
				out["items"] = sanitizeGeminiSchema(val)
			case "anyOf", "oneOf", "allOf":
				if list, ok := val.([]any); ok {
					cleaned := make([]any, 0, len(list))
					for _, item := range list {
						cleaned = append(cleaned, sanitizeGeminiSchema(item))
					}
					out[k] = cleaned
				}
			default:
				out[k] = sanitizeGeminiSchema(val)
			}
		}
		return out
	case []any:
		out := make([]any, len(cur))
		for i, elem := range cur {
			out[i] = sanitizeGeminiSchema(elem)
		}
		return out
	default:
		return v
	}
}

func (p *Proxy) buildGeminiRequest(
	req map[string]any,
	provider vault.ProviderEntry,
	modelCfg *vault.ModelEntry,
	keyDomain string,
) (map[string]any, map[string]bool) {
	model := asString(req["model"])
	out := map[string]any{}

	genCfg := map[string]any{}
	if v, ok := req["temperature"]; ok {
		genCfg["temperature"] = v
	}
	if v, ok := req["top_p"]; ok {
		genCfg["topP"] = v
	}
	if v := asInt64(req["max_output_tokens"]); v > 0 {
		genCfg["maxOutputTokens"] = v
	}
	if reasoning, ok := req["reasoning"].(map[string]any); ok {
		effort := normalizeReasoningEffort(asString(reasoning["effort"]))
		if effort != "" && effort != "none" {
			if strings.Contains(strings.ToLower(model), "gemini-3") {
				if level := effortToGeminiThinkingLevel(effort); level != "" {
					genCfg["thinkingConfig"] = map[string]any{
						"includeThoughts": true,
						"thinkingLevel":   level,
					}
				}
			} else if budget := effortToAnthropicBudget(effort); budget > 0 {
				genCfg["thinkingConfig"] = map[string]any{
					"includeThoughts": true,
					"thinkingBudget":  budget,
				}
			}
		}
	}
	if len(genCfg) > 0 {
		out["generationConfig"] = genCfg
	}

	var sysParts []map[string]any
	if inst := strings.TrimSpace(asString(req["instructions"])); inst != "" {
		sysParts = append(sysParts, map[string]any{"text": inst})
	}

	contents := make([]map[string]any, 0, 8)
	appendPart := func(role string, part map[string]any) {
		if len(contents) > 0 && asString(contents[len(contents)-1]["role"]) == role {
			parts := contents[len(contents)-1]["parts"].([]map[string]any)
			contents[len(contents)-1]["parts"] = append(parts, part)
			return
		}
		contents = append(contents, map[string]any{
			"role":  role,
			"parts": []map[string]any{part},
		})
	}

	// Track call_id -> function name so functionResponse carries the exact name.
	callNames := make(map[string]string)

	items := normalizeInputItems(req["input"])
	for _, item := range items {
		itemType := asString(item["type"])
		role := asString(item["role"])

		switch itemType {
		case "reasoning":
			enc := asString(item["encrypted_content"])
			if sig, _, ok := unwrapSignatureEnvelope(enc, "google", model, keyDomain); ok {
				part := map[string]any{
					"thought":          true,
					"text":             extractReasoningText(item),
					"thoughtSignature": sig,
				}
				appendPart("model", part)
			}

		case "function_call":
			callID := asString(item["call_id"])
			if callID == "" {
				callID = asString(item["id"])
			}
			name := asString(item["name"])
			callNames[callID] = name
			part := map[string]any{
				"functionCall": map[string]any{
					"id":   callID,
					"name": name,
					"args": parseJSONObjectOrEmpty(asString(item["arguments"])),
				},
			}
			if sig := p.lookupGeminiSignature(item, callID, model, keyDomain); sig != "" {
				part["thoughtSignature"] = sig
			}
			appendPart("model", part)

		case "custom_tool_call":
			callID := asString(item["call_id"])
			if callID == "" {
				callID = asString(item["id"])
			}
			name := asString(item["name"])
			callNames[callID] = name
			part := map[string]any{
				"functionCall": map[string]any{
					"id":   callID,
					"name": name,
					"args": map[string]any{"input": asString(item["input"])},
				},
			}
			if sig := p.lookupGeminiSignature(item, callID, model, keyDomain); sig != "" {
				part["thoughtSignature"] = sig
			}
			appendPart("model", part)

		case "function_call_output", "custom_tool_call_output":
			callID := asString(item["call_id"])
			name := callNames[callID]
			if name == "" {
				name = asString(item["name"])
			}
			if name == "" {
				name = "tool"
			}
			appendPart("user", map[string]any{
				"functionResponse": map[string]any{
					"id":   callID,
					"name": name,
					"response": map[string]any{
						"output": stringifyOutput(item["output"]),
					},
				},
			})

		default:
			if role == "system" || role == "developer" {
				if txt := extractPlainText(item["content"]); txt != "" {
					sysParts = append(sysParts, map[string]any{"text": txt})
				}
				continue
			}
			gemRole := "user"
			if role == "assistant" {
				gemRole = "model"
			}
			for _, part := range convertContentToGemini(item["content"]) {
				appendPart(gemRole, part)
			}
		}
	}

	if len(sysParts) > 0 {
		out["systemInstruction"] = map[string]any{"parts": sysParts}
	}
	out["contents"] = contents

	freeformTools := make(map[string]bool)
	if rawTools, ok := req["tools"].([]any); ok && len(rawTools) > 0 {
		decls := make([]map[string]any, 0, len(rawTools))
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
				decl := map[string]any{
					"name": asString(tm["name"]),
				}
				if desc := asString(tm["description"]); desc != "" {
					decl["description"] = desc
				}
				if params, ok := tm["parameters"]; ok && params != nil {
					decl["parameters"] = sanitizeGeminiSchema(params)
				}
				decls = append(decls, decl)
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
				decls = append(decls, map[string]any{
					"name":        name,
					"description": desc,
					"parameters": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"input": map[string]any{"type": "string"},
						},
						"required": []string{"input"},
					},
				})
			}
		}
		if len(decls) > 0 {
			out["tools"] = []map[string]any{{"functionDeclarations": decls}}
		}
	}

	mergeCustomBodies(out, provider.CustomBodies)
	if modelCfg != nil {
		mergeCustomBodies(out, modelCfg.CustomBodies)
	}
	return out, freeformTools
}

func (p *Proxy) lookupGeminiSignature(item map[string]any, callID, model, keyDomain string) string {
	if enc := asString(item["encrypted_content"]); enc != "" {
		if sig, _, ok := unwrapSignatureEnvelope(enc, "google", model, keyDomain); ok {
			return sig
		}
	}
	if wrapped, ok := p.sigSide.Get(callID); ok {
		if sig, _, ok := unwrapSignatureEnvelope(wrapped, "google", model, keyDomain); ok {
			return sig
		}
	}
	return ""
}

func convertContentToGemini(content any) []map[string]any {
	switch c := content.(type) {
	case string:
		if c == "" {
			return nil
		}
		return []map[string]any{{"text": c}}
	case []any:
		parts := make([]map[string]any, 0, len(c))
		for _, raw := range c {
			m, ok := raw.(map[string]any)
			if !ok {
				continue
			}
			switch asString(m["type"]) {
			case "input_text", "output_text", "text":
				if txt := asString(m["text"]); txt != "" {
					parts = append(parts, map[string]any{"text": txt})
				}
			case "input_image":
				imgURL := asString(m["image_url"])
				if imgURL == "" {
					if nested, ok := m["image_url"].(map[string]any); ok {
						imgURL = asString(nested["url"])
					}
				}
				if mt, b64, ok := parseDataURI(imgURL); ok {
					parts = append(parts, map[string]any{
						"inlineData": map[string]any{
							"mimeType": mt,
							"data":     b64,
						},
					})
				}
			}
		}
		return parts
	default:
		return nil
	}
}

func (p *Proxy) streamGeminiToResponses(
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

	var (
		nextOutputIdx   int
		reasoningOpen   bool
		reasoningDone   bool
		reasoningItemID string
		reasoningOutIdx int
		reasoningBuf    strings.Builder
		reasoningSig    string

		msgOpen   bool
		msgItemID string
		msgOutIdx int
		msgBuf    strings.Builder
	)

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
			"id":      reasoningItemID,
			"type":    "reasoning",
			"status":  "completed",
			"summary": []map[string]any{{"type": "summary_text", "text": full}},
		}
		if reasoningSig != "" {
			item["encrypted_content"] = wrapSignatureEnvelope("google", model, keyDomain, reasoningSig, false)
		}
		_ = sw.Emit("response.output_item.done", map[string]any{
			"output_index": reasoningOutIdx,
			"item":         item,
		})
		outputItems = append(outputItems, item)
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
		if um, ok := chunk["usageMetadata"].(map[string]any); ok {
			extractGeminiUsage(um, &usage)
		}

		cands, _ := chunk["candidates"].([]any)
		if len(cands) == 0 {
			return nil
		}
		cand, _ := cands[0].(map[string]any)
		content, _ := cand["content"].(map[string]any)
		parts, _ := content["parts"].([]any)

		for _, rawPart := range parts {
			pm, ok := rawPart.(map[string]any)
			if !ok {
				continue
			}
			sig := asString(pm["thoughtSignature"])
			if sig == "" {
				sig = asString(pm["thought_signature"])
			}

			if asBool(pm["thought"], false) {
				if sig != "" {
					reasoningSig = sig
				}
				if txt := asString(pm["text"]); txt != "" {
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
					reasoningBuf.WriteString(txt)
					_ = sw.Emit("response.reasoning_summary_text.delta", map[string]any{
						"item_id":       reasoningItemID,
						"output_index":  reasoningOutIdx,
						"summary_index": 0,
						"delta":         txt,
					})
				}
				continue
			}

			if fc, ok := pm["functionCall"].(map[string]any); ok {
				closeReasoning()
				name := asString(fc["name"])
				callID := asString(fc["id"])
				if callID == "" {
					callID = newID("call")
				}
				itemID := newID("fc")
				outIdx := nextOutputIdx
				nextOutputIdx++

				argsBytes, _ := json.Marshal(fc["args"])
				argsStr := string(argsBytes)
				if argsStr == "" || argsStr == "null" {
					argsStr = "{}"
				}

				wrappedSig := ""
				if sig != "" {
					wrappedSig = wrapSignatureEnvelope("google", model, keyDomain, sig, false)
					p.sigSide.Put(callID, wrappedSig)
				}

				if freeformTools[name] {
					unwrapped := unwrapFreeformInput(argsStr)
					item := map[string]any{
						"id":      itemID,
						"type":    "custom_tool_call",
						"status":  "completed",
						"call_id": callID,
						"name":    name,
						"input":   unwrapped,
					}
					if wrappedSig != "" {
						item["encrypted_content"] = wrappedSig
					}
					_ = sw.Emit("response.output_item.added", map[string]any{
						"output_index": outIdx,
						"item": map[string]any{
							"id": itemID, "type": "custom_tool_call", "status": "in_progress",
							"call_id": callID, "name": name, "input": "",
						},
					})
					_ = sw.Emit("response.custom_tool_call_input.delta", map[string]any{
						"item_id": itemID, "output_index": outIdx, "delta": unwrapped,
					})
					_ = sw.Emit("response.custom_tool_call_input.done", map[string]any{
						"item_id": itemID, "output_index": outIdx, "input": unwrapped,
					})
					_ = sw.Emit("response.output_item.done", map[string]any{
						"output_index": outIdx, "item": item,
					})
					outputItems = append(outputItems, item)
				} else {
					item := map[string]any{
						"id":        itemID,
						"type":      "function_call",
						"status":    "completed",
						"call_id":   callID,
						"name":      name,
						"arguments": argsStr,
					}
					if wrappedSig != "" {
						item["encrypted_content"] = wrappedSig
					}
					_ = sw.Emit("response.output_item.added", map[string]any{
						"output_index": outIdx,
						"item": map[string]any{
							"id": itemID, "type": "function_call", "status": "in_progress",
							"call_id": callID, "name": name, "arguments": "",
						},
					})
					_ = sw.Emit("response.function_call_arguments.delta", map[string]any{
						"item_id": itemID, "output_index": outIdx, "delta": argsStr,
					})
					_ = sw.Emit("response.function_call_arguments.done", map[string]any{
						"item_id": itemID, "output_index": outIdx, "arguments": argsStr,
					})
					_ = sw.Emit("response.output_item.done", map[string]any{
						"output_index": outIdx, "item": item,
					})
					outputItems = append(outputItems, item)
				}
				continue
			}

			if txt := asString(pm["text"]); txt != "" {
				closeReasoning()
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
				msgBuf.WriteString(txt)
				_ = sw.Emit("response.output_text.delta", map[string]any{
					"item_id":       msgItemID,
					"output_index":  msgOutIdx,
					"content_index": 0,
					"delta":         txt,
				})
			}
		}
		return nil
	})
	if err != nil {
		return respID, outputItems, usage, err
	}

	closeReasoning()
	if msgOpen {
		full := msgBuf.String()
		part := map[string]any{"type": "output_text", "text": full, "annotations": []any{}}
		_ = sw.Emit("response.output_text.done", map[string]any{
			"item_id": msgItemID, "output_index": msgOutIdx, "content_index": 0, "text": full,
		})
		_ = sw.Emit("response.content_part.done", map[string]any{
			"item_id": msgItemID, "output_index": msgOutIdx, "content_index": 0, "part": part,
		})
		item := map[string]any{
			"id": msgItemID, "type": "message", "status": "completed", "role": "assistant", "content": []any{part},
		}
		_ = sw.Emit("response.output_item.done", map[string]any{
			"output_index": msgOutIdx, "item": item,
		})
		outputItems = append(outputItems, item)
	}

	_ = sw.Emit("response.completed", map[string]any{
		"response": baseResp("completed", outputItems, formatResponsesUsage(usage)),
	})
	return respID, outputItems, usage, nil
}

func (p *Proxy) nonStreamGeminiToResponses(
	w http.ResponseWriter,
	rawBody []byte,
	model string,
	keyDomain string,
	freeformTools map[string]bool,
	scrubber *vault.Scrubber,
) (respID string, outputItems []any, usage UsageEvent, err error) {
	var parsed map[string]any
	if err := json.Unmarshal(rawBody, &parsed); err != nil {
		return "", nil, usage, fmt.Errorf("decode gemini response: %w", err)
	}
	if um, ok := parsed["usageMetadata"].(map[string]any); ok {
		extractGeminiUsage(um, &usage)
	}
	respID = newID("resp")
	outputItems = []any{}

	cands, _ := parsed["candidates"].([]any)
	if len(cands) > 0 {
		cand, _ := cands[0].(map[string]any)
		content, _ := cand["content"].(map[string]any)
		parts, _ := content["parts"].([]any)
		for _, rawPart := range parts {
			pm, ok := rawPart.(map[string]any)
			if !ok {
				continue
			}
			sig := asString(pm["thoughtSignature"])
			if sig == "" {
				sig = asString(pm["thought_signature"])
			}
			if asBool(pm["thought"], false) {
				item := map[string]any{
					"id":      newID("rs"),
					"type":    "reasoning",
					"status":  "completed",
					"summary": []map[string]any{{"type": "summary_text", "text": asString(pm["text"])}},
				}
				if sig != "" {
					item["encrypted_content"] = wrapSignatureEnvelope("google", model, keyDomain, sig, false)
				}
				outputItems = append(outputItems, item)
			} else if fc, ok := pm["functionCall"].(map[string]any); ok {
				name := asString(fc["name"])
				callID := asString(fc["id"])
				if callID == "" {
					callID = newID("call")
				}
				argsBytes, _ := json.Marshal(fc["args"])
				wrappedSig := ""
				if sig != "" {
					wrappedSig = wrapSignatureEnvelope("google", model, keyDomain, sig, false)
					p.sigSide.Put(callID, wrappedSig)
				}
				if freeformTools[name] {
					item := map[string]any{
						"id": newID("fc"), "type": "custom_tool_call", "status": "completed",
						"call_id": callID, "name": name, "input": unwrapFreeformInput(string(argsBytes)),
					}
					if wrappedSig != "" {
						item["encrypted_content"] = wrappedSig
					}
					outputItems = append(outputItems, item)
				} else {
					item := map[string]any{
						"id": newID("fc"), "type": "function_call", "status": "completed",
						"call_id": callID, "name": name, "arguments": string(argsBytes),
					}
					if wrappedSig != "" {
						item["encrypted_content"] = wrappedSig
					}
					outputItems = append(outputItems, item)
				}
			} else if txt := asString(pm["text"]); txt != "" {
				outputItems = append(outputItems, map[string]any{
					"id": newID("msg"), "type": "message", "status": "completed", "role": "assistant",
					"content": []map[string]any{{"type": "output_text", "text": txt, "annotations": []any{}}},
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

func extractGeminiUsage(um map[string]any, dst *UsageEvent) {
	if v := asInt64(um["promptTokenCount"]); v > 0 {
		dst.InputTokens = v
	}
	if v := asInt64(um["cachedContentTokenCount"]); v > 0 {
		dst.CachedTokens = v
	}
	if v := asInt64(um["candidatesTokenCount"]); v > 0 {
		dst.OutputTokens = v
	}
	if v := asInt64(um["thoughtsTokenCount"]); v > 0 {
		dst.ReasoningTokens = v
	}
}
