-- Finds and downloads the audio streams of a YouTube video. This is what `require("yt")` returns.
--
--   local dl = yt.new({ cacheDir = "..." })
--   local info = assert(dl:info("https://www.youtube.com/watch?v=jNQXAC9IVRw"))
--   local format = yt.bestAudio(info)
--   assert(dl:download(format, "zoo." .. format.container, function(received, total) end))
--
-- Every call blocks on the network (and `info` on QuickJS, the first time it meets a player), so a
-- UI runs it on a thread. Stream URLs expire after a few hours: download soon after `info`.
local Http = require("yt.http")
local Innertube = require("yt.innertube")
local Solver = require("yt.solver")
local Mp4 = require("yt.mp4")
local Ogg = require("yt.ogg")
local fs = require("fs")
local ffi = require("ffi")

if jit.os == "Windows" then
	ffi.cdef("void Sleep(uint32_t ms);")
else
	ffi.cdef("unsigned int sleep(unsigned int seconds);")
end

---@param seconds number
local function sleep(seconds)
	if jit.os == "Windows" then
		ffi.C.Sleep(seconds * 1000)
	else
		ffi.C.sleep(seconds)
	end
end

local yt = {}

---@class yt.Format
---@field itag number
---@field mimeType string # e.g. `audio/webm; codecs="opus"`
---@field container "webm"|"m4a"|string
---@field codec string # e.g. `opus`, `mp4a.40.2`
---@field bitrate number # Bits per second
---@field size number? # Bytes
---@field drc boolean # Dynamic range compressed: a louder, flattened copy of another format
---@field url string # Ready to fetch: its challenges are already solved
---@field userAgent string # The client's; the stream is fetched as the client that asked for it
---@field availableAt number # Unix time YouTube serves it from: after the pre-roll ads it would play

---@class yt.Info
---@field id string
---@field title string?
---@field author string?
---@field channel string? # The uploader's channel name
---@field duration number? # Seconds
---@field description string?
---@field uploadDate string? # YYYY-MM-DD when known
---@field thumbnail string? # Largest offered thumbnail URL
---@field music yt.Music? # Set for YouTube's auto-generated music uploads
---@field client string # Which innertube client the formats came from
---@field formats yt.Format[] # Audio only

---@class yt.SearchOptions
---@field kind "video"|"playlist"? # Filter; nil searches everything and keeps rendered videos/playlists
---@field limit number? # Maximum items to return; defaults to 20
---@field continuation string? # From a previous `search` result

---@class yt.SearchResult
---@field items yt.SearchItem[]
---@field continuation string? # Token for the next page, when there is one

---@class yt.Playlist
---@field id string
---@field title string
---@field channel string
---@field thumbnail string?
---@field items yt.PlaylistItem[]

---@class yt.Options
---@field cacheDir string? # Where solved players are kept between runs; memory only without one
---@field tempDir string? # Where raw streams are downloaded before remuxing; beside the destination without one

---@class yt.FormatSource
---@field id string # Video id to refresh the player response for
---@field client string # The innertube client that produced the format
---@field clientIndex number # Its index in `Innertube.clients`

---@class yt.Downloader
---@field solver yt.Solver
---@field visitor string?
---@field sources table<yt.Format, yt.FormatSource>
---@field tempDir string?
---@field info fun(self: yt.Downloader, input: string): yt.Info?, string?, yt.ErrorKind?
---@field availability fun(self: yt.Downloader, input: string): yt.ErrorKind|"ok", string?
---@field download fun(self: yt.Downloader, format: yt.Format, path: string, onProgress: fun(received: number, total: number?)?): boolean, string?, yt.ErrorKind?
---@field downloadAudio fun(self: yt.Downloader, input: string, dir: string, container: string?, onProgress: fun(received: number, total: number?)?): string?, string?, yt.Info?, yt.Format?, yt.ErrorKind?
---@field search fun(self: yt.Downloader, query: string, opts: yt.SearchOptions?): yt.SearchResult?, string?
---@field playlist fun(self: yt.Downloader, input: string): yt.Playlist?, string?
---@field thumbnail fun(self: yt.Downloader, url: string, path: string): boolean, string?
---@field close fun(self: yt.Downloader)
local Downloader = {}
Downloader.__index = Downloader

---@param opts yt.Options?
---@return yt.Downloader
function yt.new(opts)
	opts = opts or {}
	return setmetatable({ solver = Solver.new(opts.cacheDir), visitor = nil, sources = {}, tempDir = opts.tempDir }, Downloader)
end

--- The 11-character id in a watch, share, shorts, embed or music URL, or an id on its own.
---@param input string
---@return string?
function yt.videoId(input)
	local id = input:match("^[%w_-]+$")
	if id ~= nil and #id == 11 then return id end
	---@type string[]
	local patterns = {
		"[?&]v=([%w_-]+)",
		"youtu%.be/([%w_-]+)",
		"/shorts/([%w_-]+)",
		"/embed/([%w_-]+)",
		"/live/([%w_-]+)"
	}
	for _, pattern in ipairs(patterns) do
		local match = input:match(pattern) --[[@as string?]]
		if match ~= nil and #match == 11 then return match end
	end
	return nil
end

--- The playlist id in a playlist or watch URL's `list` parameter, or an id on its own.
---@param input string
---@return string?
function yt.playlistId(input)
	local list = input:match("[?&]list=([%w_-]+)") or input:match("/playlist/([%w_-]+)")
	if list ~= nil then return list end
	if input:match("^[%w_-]+$") then return input end
	return nil
end

---@param query string
---@return table<string, string>
local function parseQuery(query)
	local out = {}
	for key, value in query:gmatch("([^&=]+)=([^&]*)") do
		out[Innertube.urlDecode(key --[[@as string]] )] = Innertube.urlDecode(value --[[@as string]] )
	end
	return out
end

---@param s string
---@return string
local function urlEncode(s)
	return (s:gsub("[^%w%-%._~]", c -> string.format("%%%02X", c:byte())))
end

---@class yt.RawFormat
---@field format yt.Format
---@field n string? # The `n` challenge in its URL
---@field s string? # The signature challenge, for a ciphered format
---@field sp string? # The query parameter the solved signature goes in

--- The audio formats of a player response, with their challenges still in them.
---@param response yt.PlayerResponse
---@param client yt.Client
---@return yt.RawFormat[]
local function audioFormats(response, client)
	---@type yt.RawFormat[]
	local out = {}
	local streaming = response.streamingData
	for _, f in ipairs(streaming and streaming.adaptiveFormats or {}) do
		local mime = f.mimeType or ""
		local url, s, sp = f.url, nil, nil
		if url == nil and f.signatureCipher ~= nil then
			local cipher = parseQuery(f.signatureCipher)
			url, s, sp = cipher.url, cipher.s, cipher.sp or "signature"
		end
		if mime:find("^audio/") and url ~= nil then
			local kind = mime:match("^audio/(%w+)") or ""
			out[#out + 1] = {
				n = parseQuery(url:match("%?(.*)$") or "").n,
				s = s,
				sp = sp,
				format = {
					itag = f.itag,
					mimeType = mime,
					container = kind == "mp4" and "m4a" or kind,
					codec = mime:match('codecs="([^"]+)"') or "",
					bitrate = f.bitrate or 0,
					size = tonumber(f.contentLength),
					drc = f.isDrc == true,
					url = url,
					userAgent = client.context.userAgent,
					availableAt = 0
				}
			}
		end
	end
	return out
end

--- Solves every challenge in `raws` in one pass and writes the answers into their URLs.
---@param solver yt.Solver
---@param player yt.Player
---@param raws yt.RawFormat[]
---@return boolean ok
---@return string? err
local function solveFormats(solver, player, raws)
	---@type yt.Challenges
	local challenges = { n = {}, sig = {} }
	local seen = {}
	for _, raw in ipairs(raws) do
		if raw.n ~= nil and not seen["n" .. raw.n] then
			seen["n" .. raw.n] = true
			challenges.n[#challenges.n + 1] = raw.n
		end
		if raw.s ~= nil and not seen["s" .. raw.s] then
			seen["s" .. raw.s] = true
			challenges.sig[#challenges.sig + 1] = raw.s
		end
	end

	local answers, err = solver:solve(player, challenges)
	if answers == nil then return false, err end

	for _, raw in ipairs(raws) do
		local format = raw.format
		if raw.n ~= nil then
			local solved = answers.n and answers.n[raw.n]
			if solved == nil then return false, "no answer for n challenge " .. raw.n end
			format.url = format.url:gsub("([?&]n=)[^&]*", prefix -> prefix .. urlEncode(solved), 1)
		end
		if raw.s ~= nil then
			local solved = answers.sig and answers.sig[raw.s]
			if solved == nil then return false, "no answer for signature challenge" end
			format.url = format.url .. "&" .. raw.sp .. "=" .. urlEncode(solved)
		end
	end
	return true
end

-- Fresh visitor sessions to try when YouTube puts one in its PO token experiment; about a quarter of
-- new sessions land in it, so five in a row is rare.
local VISITOR_ATTEMPTS = 5

---@param err string?
---@return yt.ErrorKind
local function httpErrorKind(err)
	if type(err) == "string" and err:find("HTTP ", 1, true) ~= nil then return "http" end
	return "unknown"
end

--- `client`'s player response for `id` and its audio formats, challenges unsolved. A response from
--- a visitor session in YouTube's PO token experiment is asked for again under a fresh visitor id.
---@param self yt.Downloader
---@param id string
---@param client yt.Client
---@param sts number?
---@param attempt number
---@return yt.PlayerResponse? response
---@return yt.RawFormat[]? raws
---@return string? err
---@return yt.ErrorKind? kind
local function playerFormats(self, id, client, sts, attempt)
	local visitor, visitorErr = self:visitorData()
	if visitor == nil then return nil, nil, visitorErr, httpErrorKind(visitorErr) end
	local response, err = Innertube.player(client, id, visitor, sts)
	if response == nil then return nil, nil, err, httpErrorKind(err) end

	local playability = response.playabilityStatus or {}
	local kind = Innertube.playabilityKind(playability)
	if kind ~= nil then
		return nil, nil, tostring(playability.status) .. ": " .. tostring(playability.reason), kind
	end

	local raws = audioFormats(response, client)
	-- The experiment follows the visitor id, so every later video would get the same cut-off URLs
	-- too: start a new visitor session. The last attempt's URLs are kept, since they still serve a
	-- stream that fits in the first MiB.
	if attempt < VISITOR_ATTEMPTS then
		for _, raw in ipairs(raws) do
			if Innertube.needsPoToken(raw.format.url) then
				self.visitor = nil
				return playerFormats(self, id, client, sts, attempt + 1)
			end
		end
	end
	return response, raws, nil, nil
end

--- Audio formats of one client for `id`, solving its URL challenges. Registers each format so
--- `download` can refetch a fresh URL for the same itag/container if a download gets a 403.
---@param id string
---@param client yt.Client
---@param clientIndex number # Its index in `Innertube.clients`
---@return yt.PlayerResponse? response
---@return yt.Format[]? formats
---@return string? err
---@return yt.ErrorKind? kind
function Downloader:formatsFromClient(id, client, clientIndex)
	local player, err
	if client.js then player, err = self.solver:player() end
	if client.js and player == nil then return nil, nil, err, httpErrorKind(err) end

	local response, raws, responseErr, kind = playerFormats(self, id, client, player and player.sts, 1)
	if response == nil or raws == nil then return nil, nil, responseErr, kind end

	local ciphered = false
	for _, raw in ipairs(raws) do ciphered = ciphered or raw.s ~= nil or raw.n ~= nil end

	local ok = true
	if ciphered and player == nil then
		ok, err = false, "challenged URLs from a client without a player"
	elseif ciphered then
		ok, err = solveFormats(self.solver, player --[[@as yt.Player]], raws)
	elseif #raws == 0 then
		ok, err = false, "no audio formats"
	end
	if not ok then return nil, nil, err, "unknown" end

	local formats = {}
	local availableAt = os.time() + 1 + Innertube.adWait(response)
	for i, raw in ipairs(raws) do
		raw.format.availableAt = availableAt
		self.sources[raw.format] = { id = id, client = client.key, clientIndex = clientIndex }
		formats[i] = raw.format
	end
	return response, formats, nil, nil
end

-- When clients disagree, the most specific refusal wins: an age gate or a private video says more
-- than one client's generic "unplayable", and a bot check matters more than a transport error.
---@type yt.ErrorKind[]
local ERROR_KIND_ORDER = { "age_restricted", "private", "bot_check", "unavailable", "http" }

--- A video's metadata and audio formats, trying each client in `Innertube.clients` until one
--- answers with formats.
---@param input string # A URL or a video id
---@return yt.Info? info
---@return string? err
---@return yt.ErrorKind? kind
function Downloader:info(input)
	local id = yt.videoId(input)
	if id == nil then return nil, "not a YouTube video: " .. input, "unknown" end

	local visitor, visitorErr = self:visitorData()
	if visitor == nil then return nil, visitorErr, httpErrorKind(visitorErr) end

	local failures = {}
	local kinds = {} ---@type table<yt.ErrorKind, boolean>
	for clientIndex, client in ipairs(Innertube.clients) do
		local response, formats, err, kind = self:formatsFromClient(id, client, clientIndex)
		if response ~= nil and formats ~= nil then
			local fields = Innertube.parseVideoInfo(response)
			if fields.uploadDate == nil or fields.title == nil or fields.author == nil or fields.description == nil then
				local metadata = Innertube.metadata(id, self.visitor --[[@as string]] )
				if metadata ~= nil then
					local extra = Innertube.parseVideoInfo(metadata)
					fields.title = fields.title or extra.title
					fields.author = fields.author or extra.author
					fields.channel = fields.channel or extra.channel
					fields.description = fields.description or extra.description
					fields.uploadDate = fields.uploadDate or extra.uploadDate
					fields.thumbnail = fields.thumbnail or extra.thumbnail
					fields.music = fields.music or extra.music
					fields.duration = fields.duration or extra.duration
				end
			end
			return {
				id = id,
				title = fields.title,
				author = fields.author,
				channel = fields.channel,
				duration = fields.duration,
				description = fields.description,
				uploadDate = fields.uploadDate,
				thumbnail = fields.thumbnail,
				music = fields.music,
				client = client.key,
				formats = formats
			}
		end
		failures[#failures + 1] = client.key .. ": " .. tostring(err)
		kinds[kind or "unknown"] = true
	end

	local kind = "unknown" ---@type yt.ErrorKind
	for _, candidate in ipairs(ERROR_KIND_ORDER) do
		if kinds[candidate] then
			kind = candidate
			break
		end
	end
	return nil, table.concat(failures, "; "), kind
end

--- Whether a video can play, from one player request to the first client and without solving
--- anything, so a playlist preview can mark age-restricted, private and removed videos cheaply.
--- Returns "ok", or the structured kind of the refusal.
---@param input string
---@return yt.ErrorKind|"ok" kind
---@return string? err
function Downloader:availability(input)
	local id = yt.videoId(input)
	if id == nil then return "unknown", "not a YouTube video: " .. input end
	local visitor, visitorErr = self:visitorData()
	if visitor == nil then return httpErrorKind(visitorErr), visitorErr end
	local client = Innertube.clients[1]
	if client == nil then return "unknown", "no YouTube client" end
	local response, err = Innertube.player(client, id, visitor)
	if response == nil then return httpErrorKind(err), err end
	local playability = response.playabilityStatus or {}
	local kind = Innertube.playabilityKind(playability)
	if kind == nil then return "ok" end
	return kind, tostring(playability.status) .. ": " .. tostring(playability.reason)
end

--- The format with the highest bitrate, skipping range-compressed copies. `container` limits it to
--- one container ("webm" for Opus, "m4a" for AAC) when one of that kind exists.
---@param info yt.Info
---@param container string?
---@return yt.Format?
function yt.bestAudio(info, container)
	local best, bestMatches
	for _, format in ipairs(info.formats) do
		if not format.drc then
			local matches = container == nil or format.container == container
			if best == nil or (matches and not bestMatches) or (matches == bestMatches and format.bitrate > best.bitrate) then
				best, bestMatches = format, matches
			end
		end
	end
	return best
end

--- A hidden temporary name next to `path` for the raw download a remuxer reads: `tag` sits before
--- the media extension, which Android's scoped storage requires the shared folder to accept.
---@param path string
---@param tag string
---@param extension string
---@return string
local function hiddenDownloadPath(path, tag, extension)
	local dir, base = path:match("^(.*[/\\])([^/\\]+)$")
	if dir == nil then dir, base = "", path end
	local stem, ext = base:match("^(.+)(%.[^%.]+)$")
	if stem == nil or stem == "" then stem, ext = base, "" end
	if extension ~= nil then ext = extension end
	return dir .. "." .. stem .. "." .. tag .. ext
end

--- Downloads `format` and remuxes it into `path`: AAC becomes a progressive MP4 and Opus becomes
--- Ogg Opus (so an Opus path should end in `.opus`). Nothing is left at `path` unless the whole
--- stream arrived and remuxed. A 403/410 from the stream URL refreshes the player response and
--- resumes the bytes already written (restarting if the range is no longer valid), moving to the
--- next innertube client if the current client's fresh URLs keep failing.
---@param format yt.Format
---@param path string
---@param onProgress fun(received: number, total: number?)?
---@return boolean ok
---@return string? err
---@return yt.ErrorKind? kind
function Downloader:download(format, path, onProgress)
	local wait = format.availableAt - os.time()
	if wait > 0 then sleep(wait) end

	local isMp4 = format.container == "m4a"
	local rawPath = hiddenDownloadPath(path, "raw", isMp4 and ".m4a" or ".webm")
	-- Android's scoped storage refuses a file in a shared Music folder whose extension is not an
	-- audio type, and `.webm` is video: the raw stream goes to a private folder when there is one,
	-- so only the remuxed audio file is ever created beside `path`.
	local tempDir = self.tempDir
	if tempDir ~= nil and tempDir ~= "" then
		fs.mkdirAll(tempDir)
		rawPath = tempDir .. "/" .. (rawPath:match("[^/\\]+$") or rawPath)
	end
	local part = Http.partialPath(path)
	local source = self.sources[format]

	local tried = {} ---@type string[]
	local triedSet = {} ---@type table<string, boolean>
	local failures = {} ---@type string[]
	local function recordTried(key)
		if not triedSet[key] then
			triedSet[key] = true
			tried[#tried + 1] = key
		end
	end
	local function failureMessage(lastErr)
		if #failures > 0 then
			return "download failed after trying " .. table.concat(tried, ", ") .. ": " .. table.concat(failures, "; ")
		end
		return "download failed after trying " .. table.concat(tried, ", ") .. ": " .. tostring(lastErr or "unknown error")
	end
	local function cleanup()
		fs.delete(rawPath)
		fs.delete(part)
	end

	local currentFormat = format
	local clientIndex = source and source.clientIndex or 1
	local currentClientKey = source and source.client or "unknown"
	recordTried(currentClientKey)
	local urlsUsedForClient = 0
	local received = 0
	local attempts = 0
	local maxAttempts = #Innertube.clients * 3
	local restartedCurrentFormat = false
	local lastKind = nil ---@type yt.ErrorKind?

	---@param old yt.Format
	---@param fresh yt.Format
	---@param bytes number
	---@return boolean
	local function canResume(old, fresh, bytes)
		if bytes <= 0 then return false end
		if fresh.size ~= nil then
			if bytes >= fresh.size then return false end
			if old.size ~= nil and old.size ~= fresh.size then return false end
			return true
		end
		return old.size == nil
	end

	---@param index number
	---@return yt.Format? fresh
	---@return string? err
	---@return yt.ErrorKind? kind
	local function refetch(index)
		if source == nil then return nil, "format has no video source to refresh", nil end
		local client = Innertube.clients[index]
		if client == nil then return nil, "no YouTube client at index " .. index, nil end
		local visitor, visitorErr = self:visitorData()
		if visitor == nil then return nil, visitorErr, httpErrorKind(visitorErr) end
		recordTried(client.key)
		local response, formats, err, kind = self:formatsFromClient(source.id, client, index)
		if response == nil or formats == nil then
			return nil, client.key .. ": " .. tostring(err), kind or "unknown"
		end
		for _, candidate in ipairs(formats) do
			if candidate.itag == format.itag and candidate.container == format.container then
				local waitSeconds = candidate.availableAt - os.time()
				if waitSeconds > 0 then sleep(waitSeconds) end
				return candidate, nil, nil
			end
		end
		return nil, client.key .. ": no itag " .. tostring(format.itag) .. " in " .. format.container, "unknown"
	end

	while true do
		attempts += 1
		if attempts > maxAttempts then
			cleanup()
			return false, failureMessage("too many download attempts"), lastKind or "unknown"
		end
		urlsUsedForClient += 1
		local startAt = received
		local ok, err, status, got = Http.downloadTo(
			currentFormat.url,
			rawPath,
			{ ["User-Agent"] = currentFormat.userAgent },
			currentFormat.size,
			onProgress,
			{ startOffset = startAt, keepPartial = true }
		)
		if ok then break end
		received = got or received
		if status ~= nil then lastKind = "http" end

		if status == 403 or status == 410 then
			failures[#failures + 1] = currentClientKey .. ": " .. tostring(err)
			local fresh = nil ---@type yt.Format?
			local freshErr = nil ---@type string?
			local freshKind = nil ---@type yt.ErrorKind?
			local foundIndex = nil ---@type number?
			if urlsUsedForClient < 2 then
				fresh, freshErr, freshKind = refetch(clientIndex)
				if fresh ~= nil then foundIndex = clientIndex end
			end
			if fresh == nil then
				if freshErr ~= nil then failures[#failures + 1] = freshErr end
				if freshKind ~= nil and freshKind ~= "unknown" then lastKind = freshKind end
				local index = clientIndex + 1
				while index <= #Innertube.clients do
					fresh, freshErr, freshKind = refetch(index)
					if fresh ~= nil then
						foundIndex = index
						break
					end
					if freshErr ~= nil then failures[#failures + 1] = freshErr end
					if freshKind ~= nil and freshKind ~= "unknown" then lastKind = freshKind end
					index += 1
				end
			end
			if fresh == nil or foundIndex == nil then
				cleanup()
				return false, failureMessage(err), lastKind or "unknown"
			end
			local oldFormat = currentFormat
			currentFormat = fresh
			if foundIndex ~= clientIndex then
				clientIndex = foundIndex
				urlsUsedForClient = 0
				local nextClient = Innertube.clients[clientIndex]
				currentClientKey = nextClient and nextClient.key or "unknown"
				recordTried(currentClientKey)
			end
			if received > 0 and not canResume(oldFormat, fresh, received) then received = 0 end
			restartedCurrentFormat = false
		elseif startAt > 0 and not restartedCurrentFormat
			and (status == 416 or (err ~= nil and err:find("^expected ")))
		then
			-- The refreshed URL did not accept the existing range; start this URL over.
			received = 0
			restartedCurrentFormat = true
		else
			cleanup()
			return false, failureMessage(err), lastKind or httpErrorKind(err)
		end
	end

	local remuxed, remuxErr
	if isMp4 then
		remuxed, remuxErr = Mp4.remux(rawPath, part)
	else
		remuxed, remuxErr = Ogg.fromWebm(rawPath, part)
	end
	if not remuxed then
		cleanup()
		return false, remuxErr or "could not remux the audio", "unknown"
	end

	fs.delete(rawPath)
	if not fs.move(part, path) then
		fs.delete(part)
		return false, "could not move the download to " .. path, "unknown"
	end
	return true, nil, nil
end

--- `info`, `bestAudio` and `download` in one: the best audio of `input` saved as
--- `<dir>/<id>.m4a` (AAC) or `<dir>/<id>.opus` (Opus).
---@param input string # A URL or a video id
---@param dir string
---@param container string? # Preferred container, see `yt.bestAudio`
---@param onProgress fun(received: number, total: number?)?
---@return string? path
---@return string? err
---@return yt.Info? info
---@return yt.Format? format
---@return yt.ErrorKind? kind
function Downloader:downloadAudio(input, dir, container, onProgress)
	local info, err, kind = self:info(input)
	if info == nil then return nil, err, nil, nil, kind end
	local format = yt.bestAudio(info, container)
	if format == nil then return nil, "no audio format", info, nil, "unknown" end

	local extension = format.container == "m4a" and "m4a" or "opus"
	local out = dir .. "/" .. info.id .. "." .. extension
	local ok, downloadErr, downloadKind = self:download(format, out, onProgress)
	if not ok then return nil, downloadErr, info, format, downloadKind or kind end
	return out, nil, info, format, nil
end

--- Downloads a thumbnail image to `path`. The caller crops or otherwise prepares it.
---@param url string
---@param path string
---@return boolean ok
---@return string? err
function yt.thumbnail(url, path)
	if type(url) ~= "string" or url == "" then return false, "no thumbnail URL" end
	local client = Innertube.clients[1]
	if client == nil then return false, "no YouTube client" end
	return Http.download(url, path, { ["User-Agent"] = client.context.userAgent })
end

---@param url string
---@param path string
---@return boolean ok
---@return string? err
function Downloader:thumbnail(url, path)
	return yt.thumbnail(url, path)
end

---@return string? visitor
---@return string? err
function Downloader:visitorData()
	if self.visitor == nil then
		local visitor, err = Innertube.visitorData()
		if visitor == nil then return nil, err end
		self.visitor = visitor
	end
	return self.visitor
end

local SEARCH_PARAMS = {
	video = "EgIQAQ%3D%3D",
	playlist = "EgIQAw%3D%3D"
}

--- Searches YouTube for videos or playlists. `opts.continuation` fetches the next page from the
--- `continuation` of a previous result. `opts.limit` (default 20) caps the number of items.
---@param query string
---@param opts yt.SearchOptions?
---@return yt.SearchResult? result
---@return string? err
function Downloader:search(query, opts)
	opts = opts or {}
	local limit = opts.limit or 20
	if limit < 1 then return nil, "search limit must be positive" end
	local kind = opts.kind
	if kind ~= nil and kind ~= "video" and kind ~= "playlist" then
		return nil, "unknown search kind: " .. tostring(kind)
	end
	if opts.continuation == nil and (type(query) ~= "string" or query == "") then
		return nil, "search query is required"
	end

	local visitor, visitorErr = self:visitorData()
	if visitor == nil then return nil, visitorErr end
	local client = Innertube.clients[1]
	if client == nil then return nil, "no YouTube client" end
	local items = {} ---@type yt.SearchItem[]
	local continuation = opts.continuation
	local first = true
	local seen = {} ---@type table<string, boolean>

	while true do
		local response, responseErr
		if first and continuation == nil then
			local params = nil ---@type string?
			if kind ~= nil then params = SEARCH_PARAMS[kind] end
			response, responseErr = Innertube.search(client, query, params, nil, visitor)
		else
			response, responseErr = Innertube.search(client, nil, nil, continuation, visitor)
		end
		if response == nil then return nil, responseErr end
		local page, pageErr = Innertube.parseSearch(response)
		if page == nil then return nil, pageErr end
		for _, item in ipairs(page.items) do
			if #items >= limit then break end
			items[#items + 1] = item
		end
		continuation = page.continuation
		first = false
		if #items >= limit or continuation == nil then break end
		if seen[continuation] then break end
		seen[continuation] = true
	end
	return { items = items, continuation = continuation }
end

--- Lists every video in a playlist (all pages), from a playlist URL or id.
---@param input string
---@return yt.Playlist? playlist
---@return string? err
function Downloader:playlist(input)
	local id = yt.playlistId(input)
	if id == nil then return nil, "not a YouTube playlist: " .. input end

	local visitor, visitorErr = self:visitorData()
	if visitor == nil then return nil, visitorErr end
	local client = Innertube.clients[1]
	if client == nil then return nil, "no YouTube client" end
	local items = {} ---@type yt.PlaylistItem[]
	local header = nil ---@type yt.PlaylistPage?
	local continuation = nil ---@type string?
	local first = true
	local seen = {} ---@type table<string, boolean>
	local browseId = "VL" .. id

	while true do
		local response, responseErr
		if first then
			response, responseErr = Innertube.browse(client, browseId, nil, visitor)
		else
			response, responseErr = Innertube.browse(client, nil, continuation, visitor)
		end
		if response == nil then return nil, responseErr end
		local page, pageErr = Innertube.parsePlaylistPage(response)
		if page == nil then return nil, pageErr end
		if first then header = page end
		for _, item in ipairs(page.items) do items[#items + 1] = item end
		continuation = page.continuation
		first = false
		if continuation == nil or seen[continuation] then break end
		seen[continuation] = true
	end

	return {
		id = (header and header.id) or id,
		title = (header and header.title) or "",
		channel = (header and header.channel) or "",
		thumbnail = header and header.thumbnail or nil,
		items = items
	}
end

function Downloader:close()
	self.solver:close()
end

return yt
