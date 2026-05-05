local cjson = require "cjson.safe"

local M = {}

-- Parse usage from a buffered JSON response body.
-- Returns prompt_tokens, completion_tokens or nil, err.
function M.from_json(body)
    if not body or body == "" then return nil, "empty body" end
    local obj, err = cjson.decode(body)
    if not obj then return nil, "json decode failed: " .. (err or "unknown") end

    local usage = obj.usage
    if not usage then return nil, "no usage field" end

    local prompt     = tonumber(usage.prompt_tokens)     or tonumber(usage.input_tokens)  or 0
    local completion = tonumber(usage.completion_tokens) or tonumber(usage.output_tokens) or 0
    return prompt, completion
end

-- Parse usage from the tail of a buffered SSE stream.
-- OpenAI emits a final chunk: data: {"usage":{"prompt_tokens":N,...}}
-- Anthropic emits a message_delta event with "usage":{"output_tokens":N}
-- and a prior message_start event with "usage":{"input_tokens":N}.
function M.from_sse(buf)
    if not buf or buf == "" then return nil, "empty buffer" end

    local prompt, completion = 0, 0
    local found = false

    -- Walk each "data: {...}" line in the buffer (tail-only, up to 4KB)
    for line in buf:gmatch("[^\n]+") do
        if line:sub(1, 6) == "data: " then
            local json_str = line:sub(7)
            if json_str ~= "[DONE]" then
                local obj = cjson.decode(json_str)
                if obj and obj.usage then
                    -- OpenAI final chunk has both prompt + completion
                    if obj.usage.prompt_tokens then
                        prompt     = tonumber(obj.usage.prompt_tokens)     or prompt
                        completion = tonumber(obj.usage.completion_tokens) or completion
                        found = true
                    end
                    -- Anthropic: message_start has input_tokens
                    if obj.usage.input_tokens then
                        prompt = tonumber(obj.usage.input_tokens) or prompt
                        found = true
                    end
                    -- Anthropic: message_delta has output_tokens
                    if obj.usage.output_tokens then
                        completion = tonumber(obj.usage.output_tokens) or completion
                        found = true
                    end
                end
            end
        end
    end

    if not found then return nil, "no usage found in SSE buffer" end
    return prompt, completion
end

return M
