-- Posts one completion request to SiliconFlow and returns the generated text.
local M = {}

local FIM_END_POINT = 'https://api.siliconflow.cn/v1/completions'
local CHAT_END_POINT = 'https://api.siliconflow.cn/v1/chat/completions'
local KEY_PATH = '~/.config/sm-ds/siliconflow.key'

---@type string?
local api_key
---@type string?
local body_dir
local request_id = 0

---@return string
function M.get_api_key()
    if not api_key then
        local path = vim.env.BENCH_API_KEY_FILE
        if not path or path == '' then
            path = KEY_PATH
        end
        local key = vim.fn.readfile(vim.fn.expand(path))[1]
        if type(key) ~= 'string' or key == '' then
            error('cannot read the API key from ' .. path)
        end
        api_key = (key:gsub('%s+$', ''))
    end
    return api_key
end

---@return string
local function get_body_dir()
    if not body_dir then
        body_dir = vim.fn.tempname()
        vim.fn.mkdir(body_dir, 'p')
        pcall(vim.uv.fs_chmod, body_dir, 448) -- 0700
    end
    return body_dir
end

--- Write the request body to a temporary file and a curl config to stdin.
--- The key stays out of argv and out of any file.
---@param end_point string
---@param body table
---@param timeout_s number
---@param headers table<string, string>?
---@return string[] cmd
---@return string config
---@return string body_path
local function make_request(end_point, body, timeout_s, headers)
    request_id = request_id + 1
    local body_path = ('%s/body-%d.json'):format(get_body_dir(), request_id)
    vim.fn.writefile({ vim.json.encode(body) }, body_path)
    headers = headers
        or {
            ['Content-Type'] = 'application/json',
            ['Authorization'] = 'Bearer ' .. M.get_api_key(),
        }
    local lines = {
        'url = ' .. vim.json.encode(end_point),
    }
    for name, value in pairs(headers) do
        table.insert(lines, 'header = ' .. vim.json.encode(name .. ': ' .. value))
    end
    vim.list_extend(lines, {
        'data = "@' .. body_path .. '"',
        'silent',
        'show-error',
        'max-time = "' .. tostring(timeout_s) .. '"',
        'write-out = "\\n%{http_code}"',
    })
    local config = table.concat(lines, '\n')
    return { 'curl', '--config', '-' }, config, body_path
end

--- Send one request and return the text of the first choice.
---@param end_point string
---@param body table Request body.
---@param timeout_s number
---@param field 'text'|'message' Where the generated text is in the choice.
---@param callback fun(text: string?, err: string?, ms: number)
---@param headers table<string, string>?
local function send(end_point, body, timeout_s, field, callback, headers)
    local cmd, config, body_path = make_request(end_point, body, timeout_s, headers)
    local started = vim.uv.hrtime()

    vim.system(cmd, { stdin = config, text = true, timeout = (timeout_s + 5) * 1000 }, function(result)
        vim.schedule(function()
            pcall(vim.fn.delete, body_path)
            local ms = (vim.uv.hrtime() - started) / 1e6
            if result.code ~= 0 then
                callback(nil, ('curl exit %d: %s'):format(result.code, (result.stderr or ''):gsub('%s+$', '')), ms)
                return
            end
            local out = result.stdout or ''
            local payload, status = out:match '^(.*)\n(%d%d%d)$'
            payload = payload or out
            if status and status ~= '200' then
                callback(nil, ('http %s: %s'):format(status, (payload:gsub('%s+', ' ')):sub(1, 200)), ms)
                return
            end
            local ok, json = pcall(vim.json.decode, payload)
            if not ok or type(json) ~= 'table' then
                callback(nil, 'invalid JSON response', ms)
                return
            end
            if json.error then
                callback(nil, 'api error: ' .. vim.inspect(json.error), ms)
                return
            end
            local choice = json.choices and json.choices[1]
            local text
            if field == 'text' then
                text = choice and choice.text
            elseif choice and type(choice.message) == 'table' then
                text = choice.message.content
            end
            if type(text) ~= 'string' then
                callback(nil, 'response has no completion text', ms)
                return
            end
            callback(text, nil, ms)
        end)
    end)
end

--- Send a request assembled by the production backend.
---@param request bilayer.OpenAIRequest
---@param timeout_s number
---@param field 'text'|'message'
---@param callback fun(text: string?, err: string?, ms: number)
function M.complete_request(request, timeout_s, field, callback)
    send(request.end_point, request.body, timeout_s, field, callback, request.headers)
end

--- Send one fill-in-the-middle request.
---@param body table Request body.
---@param timeout_s number
---@param callback fun(text: string?, err: string?, ms: number)
function M.complete(body, timeout_s, callback)
    send(FIM_END_POINT, body, timeout_s, 'text', callback)
end

--- Send one chat request.
---@param body table Request body.
---@param timeout_s number
---@param callback fun(text: string?, err: string?, ms: number)
function M.complete_chat(body, timeout_s, callback)
    send(CHAT_END_POINT, body, timeout_s, 'message', callback)
end

return M
