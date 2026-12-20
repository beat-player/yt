-- Blocking HTTP over curl-sys's easy handle. Every call here waits for its transfer; run it on a
-- thread when the caller cannot.
--
-- libcurl calls back into Lua while `curl_easy_perform` runs, and LuaJIT cannot take a callback
-- from C that a compiled trace called ("bad callback"). The functions that reach libcurl are
-- therefore kept in the interpreter.
local curl = require("curl-sys")
local fs = require("fs")

local Http = {}

-- YouTube serves a media file in pieces: a request for more than about 10 MiB at once is cut off
-- or throttled, so a download asks for this much at a time with the `range` query parameter.
local CHUNK = 10 * 1024 * 1024
local TIMEOUT = 60

jit.off(curl.request)

--- The hidden temporary file a download writes before moving it into place. Android's scoped
--- storage only lets an app create a file in a shared media folder with that folder's media
--- extension, and the leading dot keeps scanners from ingesting a half-written file.
---@param path string
---@return string
function Http.partialPath(path)
	local dir, base = path:match("^(.*[/\\])([^/\\]+)$")
	if dir == nil then dir, base = "", path end
	local stem, ext = base:match("^(.+)(%.[^%.]+)$")
	if stem == nil or stem == "" then stem, ext = base, "" end
	return dir .. "." .. stem .. ".part" .. ext
end

---@param method "GET"|"POST"
---@param url string
---@param headers table<string, string>?
---@param body string?
---@return string? body
---@return string? err
---@return number? status
local function send(method, url, headers, body)
	local res, err = curl.request({ url = url, method = method, headers = headers, body = body, timeout = TIMEOUT })
	if res == nil then return nil, err or "request failed", nil end
	if res.status < 200 or res.status >= 300 then return nil, "HTTP " .. res.status .. " from " .. url, res.status end
	return res.body, nil, res.status
end
jit.off(send)

---@param url string
---@param headers table<string, string>?
---@return string? body
---@return string? err
function Http.get(url, headers)
	return send("GET", url, headers)
end

---@param url string
---@param body string
---@param headers table<string, string>?
---@return string? body
---@return string? err
function Http.post(url, body, headers)
	return send("POST", url, headers, body)
end

---@class yt.HttpDownloadOptions
---@field startOffset number? # Bytes already in `path`; the download appends from here
---@field keepPartial boolean? # Keep `path` on HTTP 403/410 so a fresh stream URL can resume it

--- Downloads `url` in `CHUNK`-sized ranges into `path`. Without `opts.keepPartial`, no file is left
--- at `path` when a range fails. `total` is the size the server reported, when it did; without one
--- the download stops at the first short range. Returns the HTTP status and the byte count written
--- so a caller can decide whether a failed stream URL can be refreshed and resumed.
---@param url string
---@param path string
---@param headers table<string, string>?
---@param total number?
---@param onProgress fun(received: number, total: number?)?
---@param opts yt.HttpDownloadOptions?
---@return boolean ok
---@return string? err
---@return number? status
---@return number? received
function Http.downloadTo(url, path, headers, total, onProgress, opts)
	opts = opts or {}
	local startOffset = opts.startOffset or 0
	local keepPartial = opts.keepPartial == true
	local file, openErr = io.open(path, startOffset > 0 and "ab" or "wb")
	if file == nil then return false, openErr, nil, startOffset end

	local open = true
	local function closeFile()
		if not open then return true end
		open = false
		return file:close()
	end
	local received = startOffset
	local function fail(err, status)
		closeFile()
		-- A fresh signed URL can resume the bytes already written after a 403/410.
		local keep = keepPartial and (status == 403 or status == 410)
		if not keep then fs.delete(path) end
		return false, err, status, received
	end

	local ok, completed, failed, failedStatus, failedReceived = pcall(function()
		while total == nil or received < total do
			local last = received + CHUNK - 1
			if total ~= nil and last >= total then last = total - 1 end
			local sep = url:find("?", 1, true) and "&" or "?"
			local body, err, status = send("GET", url .. sep .. "range=" .. received .. "-" .. last, headers)
			if body == nil then return fail(err, status) end
			if total ~= nil and #body ~= last - received + 1 then
				return fail(string.format("expected %d bytes at %d, got %d", last - received + 1, received, #body), nil)
			end

			local wrote, writeErr = file:write(body)
			if not wrote then return fail(writeErr or "could not write the download") end
			received = received + #body
			if onProgress ~= nil then onProgress(received, total) end
			if total == nil and #body < CHUNK then break end
		end
		return true
	end)
	if not ok then
		closeFile()
		fs.delete(path)
		error(completed, 0)
	end
	if not completed then return false, failed, failedStatus, failedReceived end

	local closed, closeErr = closeFile()
	if not closed then
		fs.delete(path)
		return false, closeErr or "could not finish writing the download", nil, received
	end
	return true, nil, nil, received
end
jit.off(Http.downloadTo)

--- Downloads `url` to `path` through the hidden temporary file `Http.partialPath(path)`, which
--- is moved into place only once every range has arrived.
---@param url string
---@param path string
---@param headers table<string, string>?
---@param total number?
---@param onProgress fun(received: number, total: number?)?
---@return boolean ok
---@return string? err
function Http.download(url, path, headers, total, onProgress)
	local part = Http.partialPath(path)
	local ok, err = Http.downloadTo(url, part, headers, total, onProgress)
	if not ok then return false, err end
	if not fs.move(part, path) then
		fs.delete(part)
		return false, "could not move the download to " .. path
	end
	return true
end
jit.off(Http.download)

return Http
