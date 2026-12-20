-- A 403/410 from a googlevideo URL is answered by refreshing the player response (and trying the
-- next innertube client if the same client keeps failing). These use a fake curl layer so they
-- exercise the retry path without touching the network.
local test = require("lde-test")
local fs = require("fs")
local json = require("json")
local curl = require("curl-sys")
local yt = require("yt")
local Http = require("yt.http")
local Innertube = require("yt.innertube")

---@param name string
---@return string
local function fixture(name)
	for _, dir in ipairs({ "tests/fixtures", "fixtures", "../tests/fixtures" }) do
		local path = dir .. "/" .. name
		if fs.exists(path) then return path end
	end
	error("fixture not found: " .. name)
end

local OPUS = assert(fs.read(fixture("opus.webm")))
local VISIONOS = assert(Innertube.clients[1])
local TV_SAMSUNG = assert(Innertube.clients[2])

---@class RetryState
---@field players string[]
---@field media string[]
---@field playerCount number
---@field onMedia fun(url: string, call: number): curl.CurlResponse

---@param state RetryState
---@return fun(opts: curl.CurlOptions): curl.CurlResponse
local function fakeCurl(state)
	return function(opts)
		local url = opts.url or ""
		if url:find("/youtubei/v1/player", 1, true) then
			local decoded = json.decode(opts.body or ""):unpack()
			local clientName = decoded.context.client.clientName --[[@as string]]
			state.players[#state.players + 1] = clientName
			state.playerCount += 1
			local response = {
				playabilityStatus = { status = "OK" },
				videoDetails = {
					title = "Retry test",
					author = "Uploader",
					lengthSeconds = "1",
					shortDescription = "A description"
				},
				microformat = { playerMicroformatRenderer = { uploadDate = "2020-01-01T00:00:00Z" } },
				streamingData = {
					adaptiveFormats = {
						{
							itag = 251,
							mimeType = 'audio/webm; codecs="opus"',
							bitrate = 100000,
							contentLength = tostring(#OPUS),
							isDrc = false,
							url = "https://media.test/" .. clientName .. "/" .. state.playerCount
						}
					}
				}
			}
			return { status = 200, body = json.encode(response), contentType = "application/json", totalTime = 0 }
		elseif url:find("https://media.test/", 1, true) then
			state.media[#state.media + 1] = url
			return state.onMedia(url, #state.media)
		end
		error("unexpected request: " .. url)
	end
end

---@param handler fun(opts: curl.CurlOptions): curl.CurlResponse
---@param body fun()
---@return boolean ok
---@return string? err
local function withFakes(handler, body)
	local savedRequest = curl.request
	local savedTime = os.time
	local savedClients = Innertube.clients
	local clock = 1000
	os.time = function()
		clock += 10
		return clock
	end
	curl.request = handler
	Innertube.clients = {
		{ key = VISIONOS.key, id = VISIONOS.id, js = false, context = VISIONOS.context },
		{ key = TV_SAMSUNG.key, id = TV_SAMSUNG.id, js = false, context = TV_SAMSUNG.context }
	}
	local ok, err = pcall(body)
	curl.request = savedRequest
	os.time = savedTime
	Innertube.clients = savedClients
	if not ok then return false, tostring(err) end
	return true, nil
end

---@param out string
---@return boolean
local function noDownloadFiles(out)
	local dir, base = out:match("^(.*[/\\])([^/\\]+)$")
	if dir == nil then dir, base = "", out end
	local stem = base:match("^(.+)(%.[^%.]+)$") or base
	return not fs.exists(out)
		and not fs.exists(dir .. "." .. stem .. ".raw.webm")
		and not fs.exists(dir .. "." .. stem .. ".part.opus")
end

test.it("refreshes the player after a 403 and uses the fresh stream URL", function()
	local state = { --[[@as RetryState]]
		players = {},
		media = {},
		playerCount = 0,
		onMedia = function(_, call)
			if call == 1 then return { status = 403, body = "", contentType = "text/plain", totalTime = 0 } end
			return { status = 200, body = OPUS, contentType = "audio/webm", totalTime = 0 }
		end
	}
	local out = os.tmpname() .. ".opus"
	local clean, fakeErr = withFakes(fakeCurl(state), function()
		local dl = yt.new()
		dl.visitor = "VISITOR"
		local info = assert(dl:info("jNQXAC9IVRw"))
		local format = assert(yt.bestAudio(info, "webm"))
		local ok, err = dl:download(format, out)
		test.truthy(ok, tostring(err))
		local content = fs.read(out) or ""
		test.equal(content:sub(1, 4), "OggS")
		test.equal(#state.players, 2)
		test.equal(assert(state.players[1]), "VISIONOS")
		test.equal(assert(state.players[2]), "VISIONOS")
		test.equal(#state.media, 2)
		test.truthy(assert(state.media[1]) ~= assert(state.media[2]), "the refetched URL was downloaded")
	end)
	os.remove(out)
	test.truthy(clean, fakeErr)
end)

test.it("tries the next innertube client when one client's URLs keep returning 403", function()
	local state = { --[[@as RetryState]]
		players = {},
		media = {},
		playerCount = 0,
		onMedia = function(url)
			if url:find("https://media.test/TVHTML5/", 1, true) then
				return { status = 200, body = OPUS, contentType = "audio/webm", totalTime = 0 }
			end
			return { status = 403, body = "", contentType = "text/plain", totalTime = 0 }
		end
	}
	local out = os.tmpname() .. ".opus"
	local clean, fakeErr = withFakes(fakeCurl(state), function()
		local dl = yt.new()
		dl.visitor = "VISITOR"
		local info = assert(dl:info("jNQXAC9IVRw"))
		local format = assert(yt.bestAudio(info, "webm"))
		local ok, err = dl:download(format, out)
		test.truthy(ok, tostring(err))
		test.equal((fs.read(out) or ""):sub(1, 4), "OggS")
		test.equal(#state.players, 3)
		test.equal(assert(state.players[1]), "VISIONOS")
		test.equal(assert(state.players[2]), "VISIONOS")
		test.equal(assert(state.players[3]), "TVHTML5")
		local lastMedia = tostring(state.media[#state.media])
		test.truthy(lastMedia:find("https://media.test/TVHTML5/", 1, true))
	end)
	os.remove(out)
	test.truthy(clean, fakeErr)
end)

test.it("fails clearly, naming every client tried, when every client returns 403", function()
	local state = { --[[@as RetryState]]
		players = {},
		media = {},
		playerCount = 0,
		onMedia = function()
			return { status = 403, body = "", contentType = "text/plain", totalTime = 0 }
		end
	}
	local out = os.tmpname() .. ".opus"
	local clean, fakeErr = withFakes(fakeCurl(state), function()
		local dl = yt.new()
		dl.visitor = "VISITOR"
		local info = assert(dl:info("jNQXAC9IVRw"))
		local format = assert(yt.bestAudio(info, "webm"))
		local ok, err = dl:download(format, out)
		test.falsy(ok)
		test.truthy(err)
		local message = err or ""
		test.truthy(message:find("visionos", 1, true), message)
		test.truthy(message:find("tv_samsung", 1, true), message)
		test.truthy(message:find("403", 1, true), message)
		test.truthy(noDownloadFiles(out), "no temporary download files are left behind")
	end)
	os.remove(out)
	test.truthy(clean, fakeErr)
end)

test.it("appends a resumed download from the bytes already written", function()
	local path = os.tmpname()
	local file = assert(io.open(path, "wb"))
	file:write("hello")
	file:close()
	local seenUrl = nil
	local savedRequest = curl.request
	curl.request = function(opts)
		seenUrl = opts.url
		return { status = 200, body = "world", totalTime = 0 }
	end
	local ok, err, _, received = Http.downloadTo(
		"https://resume.test/audio",
		path,
		nil,
		10,
		nil,
		{ startOffset = 5, keepPartial = true }
	)
	curl.request = savedRequest
	local content = fs.read(path) or ""
	os.remove(path)
	test.truthy(ok, tostring(err))
	test.equal(received, 10)
	test.equal(content, "helloworld")
	test.truthy(seenUrl ~= nil and seenUrl:find("range=5%-9", 1))
end)

test.it("starts a new visitor session when YouTube puts the first one in its PO token experiment", function()
	local visitors = {} ---@type string[]
	local playerVisitors = {} ---@type string[]
	local handler = function(opts)
		local url = opts.url or ""
		if url:find("/sw.js_data", 1, true) then
			local visitor = "VISITOR" .. (#visitors + 1)
			visitors[#visitors + 1] = visitor
			local body = ")]}'\n[[0,0,[[[0,0,0,0,0,0,0,0,0,0,0,0,0,\"" .. visitor .. "\"]]]]]"
			return { status = 200, body = body, contentType = "application/json", totalTime = 0 }
		elseif url:find("/youtubei/v1/player", 1, true) then
			local visitor = opts.headers["X-Goog-Visitor-Id"]
			playerVisitors[#playerVisitors + 1] = visitor
			-- The real list is comma-separated and URL-encoded, the experiment among others.
			local fexp = visitor == "VISITOR1" and "51552689%2C52227522%2C51565116" or "51552689%2C51565116"
			local response = {
				playabilityStatus = { status = "OK" },
				videoDetails = { title = "T", author = "A", lengthSeconds = "1", shortDescription = "D" },
				microformat = { playerMicroformatRenderer = { uploadDate = "2020-01-01T00:00:00Z" } },
				streamingData = {
					adaptiveFormats = {
						{
							itag = 251,
							mimeType = 'audio/webm; codecs="opus"',
							bitrate = 100000,
							contentLength = "10",
							url = "https://media.test/a?fexp=" .. fexp .. "&c=VISIONOS"
						}
					}
				}
			}
			return { status = 200, body = json.encode(response), contentType = "application/json", totalTime = 0 }
		end
		error("unexpected request: " .. url)
	end
	local clean, fakeErr = withFakes(handler, function()
		local dl = yt.new()
		local info = assert(dl:info("jNQXAC9IVRw"))
		test.equal(dl.visitor, "VISITOR2")
		test.falsy(Innertube.needsPoToken(assert(info.formats[1]).url))
		test.truthy(Innertube.needsPoToken("https://media.test/a?fexp=51552689%2C52227522&c=VISIONOS"))
		test.falsy(Innertube.needsPoToken("https://media.test/a?fexp=152227522&c=VISIONOS"))
		assert(dl:info("jNQXAC9IVRw"))
		test.equal(#visitors, 2)
		test.equal(table.concat(playerVisitors, ","), "VISITOR1,VISITOR2,VISITOR2")
	end)
	test.truthy(clean, fakeErr)
end)
