-- YouTube's internal API (innertube): which clients to pretend to be, the visitor id it wants with
-- every request, the `/player`, `/search` and `/browse` responses, and the shapes they come in.
--
-- The clients mirror yt-dlp's `INNERTUBE_CLIENTS` (yt_dlp/extractor/youtube/_base.py). When YouTube
-- stops answering one of them, yt-dlp's next change to that table is the fix to copy here.
local json = require("json")
local Http = require("yt.http")

local Innertube = {}

local BROWSER_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " .. "(KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36"

---@class yt.Client
---@field key string # yt-dlp's name for it
---@field id number # X-YouTube-Client-Name
---@field context table # `context.client` of a request
---@field js boolean # Its stream URLs carry challenges only the player's JavaScript can solve

-- Tried in this order. visionos needs no player JavaScript and no PO token; tv_samsung needs the
-- player for its `n` and signature challenges, also without a PO token.
---@type yt.Client[]
Innertube.clients = {
	{
		key = "visionos",
		id = 101,
		js = false,
		context = {
			clientName = "VISIONOS",
			clientVersion = "1.02",
			deviceMake = "Apple",
			deviceModel = "RealityDevice17,1",
			userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 " .. "(KHTML, like Gecko) Version/26.0 Safari/605.1.15",
			osName = "visionOS",
			osVersion = "26.5.23O471",
			hl = "en"
		}
	},
	{
		key = "tv_samsung",
		id = 7,
		js = true,
		context = {
			clientName = "TVHTML5",
			clientVersion = "5.20260707",
			deviceMake = "Samsung",
			deviceModel = "UKS9800",
			userAgent = "Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 " .. "(KHTML, like Gecko) Version/2.4.0 TV Safari/538.1",
			osName = "Tizen",
			osVersion = "2.4.0",
			hl = "en"
		}
	}
}

-- The web client's player response still carries `microformat` (upload date) even when it refuses
-- to play without a PO token; `visionos` and `tv_samsung` omit it. Used only to read metadata.
---@type yt.Client
Innertube.metadataClient = {
	key = "web",
	id = 1,
	js = false,
	context = {
		clientName = "WEB",
		clientVersion = "2.20260707.00.00",
		userAgent = BROWSER_UA,
		hl = "en",
		gl = "US"
	}
}

-- YouTube puts a share of visitor sessions in an experiment whose stream URLs serve only about the
-- first MiB without a PO token and answer every later byte with HTTP 403; the experiment id rides
-- in the URL's `fexp` list. A fresh visitor id usually lands outside it.
local PO_TOKEN_EXPERIMENT = "52227522"

--- Whether a stream URL comes from a session that needs a PO token for anything past its first MiB.
---@param url string
---@return boolean
function Innertube.needsPoToken(url)
	local fexp = url:match("[?&]fexp=([^&]*)")
	if fexp == nil then return false end
	for id in fexp:gsub("%%2C", ","):gmatch("[^,]+") do
		if id == PO_TOKEN_EXPERIMENT then return true end
	end
	return false
end

---@param s string
---@return string
local function urlDecode(s)
	return (s:gsub("%+", " "):gsub("%%(%x%x)", hex -> string.char(tonumber(hex, 16) --[[@as number]] )))
end
Innertube.urlDecode = urlDecode

--- The visitor id YouTube expects in `X-Goog-Visitor-Id`; without it every client is asked to sign
--- in. `sw.js_data` hands one out in a couple of kilobytes, where the watch page is over a megabyte.
---@return string? visitorData
---@return string? err
function Innertube.visitorData()
	local body, err = Http.get("https://www.youtube.com/sw.js_data", { ["User-Agent"] = BROWSER_UA })
	if body == nil then return nil, err end

	-- The JSON is behind an anti-XSSI prefix: `)]}'` and a newline.
	local ok, root = pcall(json.decode, ((body:gsub("^%)%]}'\n?", ""))))
	if not ok then return nil, "sw.js_data is not JSON: " .. tostring(root) end
	local data = root:unpack()
	local value = data[1] and data[1][3] and data[1][3][1] and data[1][3][1][1] and data[1][3][1][1][14]
	if type(value) ~= "string" then return nil, "sw.js_data has no visitor data" end
	return urlDecode(value)
end

---@class yt.ApiFormat
---@field itag number
---@field mimeType string?
---@field url string?
---@field signatureCipher string?
---@field bitrate number?
---@field contentLength string?
---@field isDrc boolean?

---@class yt.Thumbnail
---@field url string
---@field width number?
---@field height number?

---@class yt.ThumbnailList
---@field thumbnails yt.Thumbnail[]?

---@class yt.Microformat
---@field playerMicroformatRenderer { uploadDate: string?, publishDate: string? }?

---@class yt.Playability
---@field status string?
---@field reason string?
---@field messages string[]?
---@field desktopLegacyAgeGateReason number?

---@class yt.PlayerResponse
---@field playabilityStatus yt.Playability?
---@field streamingData { adaptiveFormats: yt.ApiFormat[]? }?
---@field videoDetails {
---	title: string?,
---	author: string?,
---	channelId: string?,
---	lengthSeconds: string?,
---	shortDescription: string?,
---	thumbnail: yt.ThumbnailList?
---}?
---@field microformat yt.Microformat?
---@field adPlacements any[]? # Ad shapes are walked defensively in `adWait`
---@field adSlots any[]?

---@class yt.SearchItem
---@field kind "video"|"playlist"
---@field id string
---@field title string
---@field channel string
---@field channelId string?
---@field duration number?
---@field thumbnail string?
---@field videoCount number?
---@field published string?

---@class yt.SearchPage
---@field items yt.SearchItem[]
---@field continuation string?

---@class yt.PlaylistItem
---@field id string
---@field title string
---@field channel string
---@field duration number?
---@field index number
---@field errorKind yt.ErrorKind?

---@class yt.PlaylistPage
---@field id string?
---@field title string?
---@field channel string?
---@field thumbnail string?
---@field items yt.PlaylistItem[]
---@field continuation string?

---@alias yt.ErrorKind "age_restricted"|"bot_check"|"unavailable"|"private"|"http"|"unknown"

--- The structured kind of a player response's refusal, or nil when it can play. YouTube words the
--- same status differently per client: an age gate and the bot check are both LOGIN_REQUIRED, and
--- a private video answers "Please sign in" with the reason only in `messages`.
---@param playability yt.Playability
---@return yt.ErrorKind? kind
function Innertube.playabilityKind(playability)
	local status = playability.status
	if status == nil or status == "OK" then return nil end
	local text = (playability.reason or ""):lower()
	for _, message in ipairs(playability.messages or {}) do
		text = text .. " " .. message:lower()
	end
	if playability.desktopLegacyAgeGateReason ~= nil or status == "AGE_CHECK_REQUIRED"
		or status == "AGE_VERIFICATION_REQUIRED" or text:find("confirm your age", 1, true) ~= nil
		or text:find("age-restricted", 1, true) ~= nil or text:find("inappropriate for some users", 1, true) ~= nil then
		return "age_restricted"
	end
	if text:find("not a bot", 1, true) ~= nil then return "bot_check" end
	if text:find("private video", 1, true) ~= nil then return "private" end
	return "unavailable"
end

---@class yt.Music
---@field title string
---@field artist string
---@field album string?
---@field year number?

---@class yt.VideoInfoFields
---@field title string?
---@field author string?
---@field channel string?
---@field duration number?
---@field description string?
---@field uploadDate string?
---@field thumbnail string?
---@field music yt.Music?

---@param client yt.Client
---@param endpoint string
---@param request table
---@param visitorData string
---@return table? response
---@return string? err
local function post(client, endpoint, request, visitorData)
	local body, err = Http.post("https://www.youtube.com/youtubei/v1/" .. endpoint .. "?prettyPrint=false", json.encode(request), {
		["Content-Type"] = "application/json",
		["User-Agent"] = client.context.userAgent,
		["X-YouTube-Client-Name"] = tostring(client.id),
		["X-YouTube-Client-Version"] = client.context.clientVersion,
		["X-Goog-Visitor-Id"] = visitorData,
		["Origin"] = "https://www.youtube.com"
	})
	if body == nil then return nil, err end

	local ok, root = pcall(json.decode, body)
	if not ok then return nil, client.key .. " " .. endpoint .. " response is not JSON" end
	return root:unpack()
end

--- Asks for a video's player response as `client`.
---@param client yt.Client
---@param videoId string
---@param visitorData string
---@param sts number? # The player's signature timestamp; needed by a client whose URLs are signed
---@return yt.PlayerResponse? response
---@return string? err
function Innertube.player(client, videoId, visitorData, sts)
	local request = { context = { client = client.context }, videoId = videoId, contentCheckOk = true, racyCheckOk = true }
	if sts ~= nil then
		request.playbackContext = {
			contentPlaybackContext = { html5Preference = "HTML5_PREF_WANTS", signatureTimestamp = sts }
		}
	end
	return post(client, "player", request, visitorData)
end

--- The web client's player response for a video's metadata (upload date and, when the stream client
--- left them out, title/description). It does not need formats from this response.
---@param videoId string
---@param visitorData string
---@return yt.PlayerResponse? response
---@return string? err
function Innertube.metadata(videoId, visitorData)
	return Innertube.player(Innertube.metadataClient, videoId, visitorData)
end

--- A page of search results, either a fresh query or the next page of a previous one.
---@param client yt.Client
---@param query string? # Required for a fresh search
---@param params string? # The filter, e.g. `EgIQAQ%3D%3D` for videos, `EgIQAw%3D%3D` for playlists
---@param continuation string? # From a previous page
---@param visitorData string
---@return table? response
---@return string? err
function Innertube.search(client, query, params, continuation, visitorData)
	---@type table
	local request = { context = { client = client.context } }
	if continuation ~= nil then
		request.continuation = continuation
	else
		request.query = query
		if params ~= nil then request.params = params end
	end
	return post(client, "search", request, visitorData)
end

--- A `/browse` request: a playlist's first page (`VL<id>`) or one of its continuation pages.
---@param client yt.Client
---@param browseId string? # `VL<playlist id>`, for the first page
---@param continuation string? # From a previous page
---@param visitorData string
---@return table? response
---@return string? err
function Innertube.browse(client, browseId, continuation, visitorData)
	---@type table
	local request = { context = { client = client.context } }
	if continuation ~= nil then
		request.continuation = continuation
	else
		request.browseId = browseId
	end
	return post(client, "browse", request, visitorData)
end

--- `value[k1][k2]...`, or nil as soon as a step is not a table.
---@param value any
---@param ... string
---@return any
local function dig(value, ...)
	for i = 1, select("#", ...) do
		if type(value) ~= "table" then return nil end
		value = value[select(i, ...)]
	end
	return value
end

--- How long YouTube holds back a video's streams for the ads it would play first: until the first
--- skippable moment, or the end, of each pre-roll. A stream fetched sooner answers 403. Follows
--- yt-dlp's `_get_available_at_timestamp`.
---@param response yt.PlayerResponse
---@return number seconds
function Innertube.adWait(response)
	local renderers = {}
	for _, placement in ipairs(response.adPlacements or {}) do
		if dig(placement, "adPlacementRenderer", "config", "adPlacementConfig", "kind") == "AD_PLACEMENT_KIND_START" then
			renderers[#renderers + 1] = dig(placement, "adPlacementRenderer", "renderer")
		end
	end
	for _, slot in ipairs(response.adSlots or {}) do
		if dig(slot, "adSlotRenderer", "adSlotMetadata", "triggerEvent") == "SLOT_TRIGGER_EVENT_BEFORE_CONTENT" then
			local content = dig(
				slot,
				"adSlotRenderer",
				"fulfillmentContent",
				"fulfilledLayout",
				"playerBytesAdLayoutRenderer",
				"renderingContent"
			)
			renderers[#renderers + 1] = content
			local sequential = dig(content, "playerBytesSequentialLayoutRenderer", "sequentialLayouts") or {}
			for _, inner in ipairs(sequential --[[@as table]] ) do
				renderers[#renderers + 1] = dig(inner, "playerBytesAdLayoutRenderer", "renderingContent")
			end
		end
	end

	local wait = 0
	for _, renderer in ipairs(renderers) do
		local ad = dig(renderer, "instreamVideoAdRenderer")
		if type(ad) == "table" then
			local skip = tonumber(ad.skipOffsetMilliseconds)
			local length
			for value in ("&" .. tostring(ad.playerVars or "")):gmatch("&length_seconds=(%d+)") do length = tonumber(value) end
			wait = wait + (skip and skip / 1000 or length or 0)
		end
	end
	return math.ceil(wait)
end

-- ────────────────────────────────────────────────────────────────
-- response parsing
-- ────────────────────────────────────────────────────────────────

--- Text of a `{ runs = ... }` or `{ simpleText = ... }` field.
---@param value any
---@return string?
local function textOf(value)
	if type(value) == "string" then return value end
	if type(value) ~= "table" then return nil end
	if type(value.simpleText) == "string" then return value.simpleText end
	if type(value.runs) == "table" then
		local parts = {}
		for _, run in ipairs(value.runs) do
			if type(run) == "table" and type(run.text) == "string" then parts[#parts + 1] = run.text end
		end
		if #parts > 0 then return table.concat(parts) end
	end
	return nil
end

--- The largest URL in a `{ thumbnails = ... }` field.
---@param value any
---@return string?
local function largestThumbnail(value)
	local list = type(value) == "table" and value.thumbnails or nil
	if type(list) ~= "table" then return nil end
	local best, bestArea = nil, -1
	for _, item in ipairs(list) do
		if type(item) == "table" and type(item.url) == "string" then
			local area = (tonumber(item.width) or 0) * (tonumber(item.height) or 0)
			if best == nil or area > bestArea then best, bestArea = item.url, area end
		end
	end
	return best
end

--- Seconds from a YouTube length text such as `0:19` or `1:02:03`.
---@param value any
---@return number?
local function parseDuration(value)
	local text = textOf(value)
	if text == nil then return nil end
	local h, m, s = text:match("^(%d+):(%d+):(%d+)$")
	if h ~= nil and m ~= nil and s ~= nil then
		return (tonumber(h) or 0) * 3600 + (tonumber(m) or 0) * 60 + (tonumber(s) or 0)
	end
	local minutes, seconds = text:match("^(%d+):(%d+)$")
	if minutes ~= nil and seconds ~= nil then return (tonumber(minutes) or 0) * 60 + (tonumber(seconds) or 0) end
	local plain = text:match("^(%d+)")
	if plain ~= nil then return tonumber(plain) or 0 end
	return nil
end

--- The channel name and id in a renderer's byline fields.
---@param renderer table
---@return string channel
---@return string? channelId
local function bylineOf(renderer)
	local byline = renderer.shortBylineText or renderer.ownerText or renderer.longBylineText
	local channel = textOf(byline) or ""
	local channelId = type(renderer.channelId) == "string" and renderer.channelId or nil
	if channelId == nil and type(byline) == "table" and type(byline.runs) == "table" then
		for _, run in ipairs(byline.runs) do
			local id = dig(run, "navigationEndpoint", "browseEndpoint", "browseId")
			if type(id) == "string" then
				channelId = id
				break
			end
		end
	end
	return channel, channelId
end

---@param renderer table
---@return yt.SearchItem?
local function parseVideoRenderer(renderer)
	local id = renderer.videoId
	if type(id) ~= "string" then return nil end
	local channel, channelId = bylineOf(renderer)
	local published = textOf(renderer.publishedTimeText)
	return {
		kind = "video",
		id = id,
		title = textOf(renderer.title) or "",
		channel = channel,
		channelId = channelId,
		duration = parseDuration(renderer.lengthText),
		thumbnail = largestThumbnail(renderer.thumbnail) or ("https://i.ytimg.com/vi/" .. id .. "/hqdefault.jpg"),
		published = published
	}
end

---@param renderer table
---@return yt.SearchItem?
local function parsePlaylistRenderer(renderer)
	local id = renderer.playlistId
	if type(id) ~= "string" then
		local browseId = dig(renderer, "navigationEndpoint", "browseEndpoint", "browseId")
		if type(browseId) == "string" and browseId:sub(1, 2) == "VL" then id = browseId:sub(3) end
	end
	if type(id) ~= "string" then return nil end
	local countText = textOf(renderer.videoCountText) or textOf(renderer.videoCountShortText)
	local videoCount = nil
	if countText ~= nil then
		local digits = countText:match("(%d[%d,]*)")
		if digits ~= nil then videoCount = tonumber((digits:gsub(",", ""))) end
	end
	local channel = bylineOf(renderer)
	return {
		kind = "playlist",
		id = id,
		title = textOf(renderer.title) or "",
		channel = channel,
		videoCount = videoCount,
		thumbnail = largestThumbnail(renderer.thumbnail)
	}
end

--- Pulls the search items and the next continuation token out of a `/search` response.
---@param response any
---@return yt.SearchPage? page
---@return string? err
function Innertube.parseSearch(response)
	if type(response) ~= "table" then return nil, "search response is not an object" end
	if type(response.error) == "table" then
		local message = response.error.message
		return nil, type(message) == "string" and message or "search failed"
	end

	local items = {} ---@type yt.SearchItem[]
	local continuation = nil ---@type string?
	local found = false

	---@param container any
	local function readContinuation(container)
		if type(container) ~= "table" then return end
		if type(container.nextContinuationData) == "table" and type(container.nextContinuationData.continuation) == "string" then
			continuation = container.nextContinuationData.continuation
		end
		local token = dig(container, "continuationEndpoint", "continuationCommand", "token")
		if type(token) == "string" then continuation = token end
		if type(container.continuations) == "table" then
			for _, entry in ipairs(container.continuations) do readContinuation(entry) end
		end
		if type(container.continuationItemRenderer) == "table" then readContinuation(container.continuationItemRenderer) end
	end

	---@param entry any
	local function addEntry(entry)
		if type(entry) ~= "table" then return end
		if type(entry.videoRenderer) == "table" then
			local item = parseVideoRenderer(entry.videoRenderer)
			if item ~= nil then items[#items + 1] = item end
		elseif type(entry.compactVideoRenderer) == "table" then
			local item = parseVideoRenderer(entry.compactVideoRenderer)
			if item ~= nil then items[#items + 1] = item end
		elseif type(entry.playlistRenderer) == "table" then
			local item = parsePlaylistRenderer(entry.playlistRenderer)
			if item ~= nil then items[#items + 1] = item end
		elseif type(entry.compactPlaylistRenderer) == "table" then
			local item = parsePlaylistRenderer(entry.compactPlaylistRenderer)
			if item ~= nil then items[#items + 1] = item end
		elseif type(entry.continuationItemRenderer) == "table" then
			readContinuation(entry)
		elseif type(entry.richItemRenderer) == "table" then
			addEntry(entry.richItemRenderer.content)
		end
	end

	local contents = response.contents
	if type(contents) == "table" then
		---@type any
		local sectionList = nil
		if type(contents.sectionListRenderer) == "table" then
			sectionList = contents.sectionListRenderer
		elseif type(contents.twoColumnSearchResultsRenderer) == "table" then
			sectionList = dig(contents, "twoColumnSearchResultsRenderer", "primaryContents", "sectionListRenderer")
		end
		if type(sectionList) == "table" then
			found = true
			readContinuation(sectionList)
			for _, section in ipairs(sectionList.contents or {}) do
				if type(section) == "table" then
					if type(section.itemSectionRenderer) == "table" then
						local inner = section.itemSectionRenderer
						readContinuation(inner)
						for _, entry in ipairs(inner.contents or {}) do addEntry(entry) end
					else
						addEntry(section)
					end
				end
			end
		end
	end

	local continuationContents = response.continuationContents
	if type(continuationContents) == "table" and type(continuationContents.itemSectionContinuation) == "table" then
		found = true
		local inner = continuationContents.itemSectionContinuation
		readContinuation(inner)
		for _, entry in ipairs(inner.contents or {}) do addEntry(entry) end
	end

	if type(response.onResponseReceivedCommands) == "table" then
		for _, command in ipairs(response.onResponseReceivedCommands) do
			local entries = dig(command, "appendContinuationItemsAction", "continuationItems")
			if type(entries) == "table" then
				found = true
				for _, entry in ipairs(entries) do addEntry(entry) end
			end
		end
	end

	if not found then return nil, "unexpected search response" end
	return { items = items, continuation = continuation }
end

---@param renderer table
---@param fallbackIndex number
---@return yt.PlaylistItem?
local function parsePlaylistVideo(renderer, fallbackIndex)
	local id = renderer.videoId
	if type(id) ~= "string" then return nil end
	local duration = tonumber(renderer.lengthSeconds)
	if duration == nil then duration = parseDuration(renderer.lengthText) end
	local indexText = textOf(renderer.index)
	local index = indexText and indexText:match("(%d+)")
	return {
		id = id,
		title = textOf(renderer.title) or "",
		channel = textOf(renderer.shortBylineText) or textOf(renderer.longBylineText) or "",
		duration = duration,
		index = tonumber(index) or fallbackIndex,
		-- The browse response flags removed and private rows but carries nothing about age gates;
		-- those only show up in a player request (see `Downloader:availability`).
		errorKind = renderer.isPlayable == false and "unavailable" or nil
	}
end

--- Finds the first table under `key`, walking the response tree defensively. Responses differ
--- between clients in how many wrapper boxes sit around a renderer.
---@param root any
---@param key string
---@param depth number
---@return table?
local function findRenderer(root, key, depth)
	if type(root) ~= "table" or depth > 10 then return nil end
	local found = root[key]
	if type(found) == "table" then return found end
	for _, value in pairs(root) do
		if type(value) == "table" then
			local nested = findRenderer(value, key, depth + 1)
			if nested ~= nil then return nested end
		end
	end
	return nil
end

--- Pulls the playlist header (first page only), items and next continuation token out of a
--- `/browse` response.
---@param response any
---@return yt.PlaylistPage? page
---@return string? err
function Innertube.parsePlaylistPage(response)
	if type(response) ~= "table" then return nil, "playlist response is not an object" end
	if type(response.error) == "table" then
		local message = response.error.message
		return nil, type(message) == "string" and message or "playlist request failed"
	end

	local header = findRenderer(response, "playlistHeaderRenderer", 0)
	local list = findRenderer(response, "playlistVideoListRenderer", 0)
		or findRenderer(response, "playlistVideoListContinuation", 0)

	if header == nil and list == nil then
		local alert = findRenderer(response, "alertRenderer", 0) or findRenderer(response, "alertWithButtonRenderer", 0)
		local message = alert and textOf(alert.text) or nil
		return nil, message or "unexpected playlist response"
	end

	local items = {} ---@type yt.PlaylistItem[]
	local continuation = nil ---@type string?
	if type(list) == "table" then
		for _, entry in ipairs(list.contents or {}) do
			if type(entry) == "table" then
				if type(entry.playlistVideoRenderer) == "table" then
					local item = parsePlaylistVideo(entry.playlistVideoRenderer, #items + 1)
					if item ~= nil then items[#items + 1] = item end
				elseif type(entry.continuationItemRenderer) == "table" then
					local token = dig(entry, "continuationItemRenderer", "continuationEndpoint", "continuationCommand", "token")
					if type(token) == "string" then continuation = token end
				end
			end
		end
		if type(list.continuations) == "table" then
			for _, entry in ipairs(list.continuations) do
				local token = dig(entry, "nextContinuationData", "continuation")
				if type(token) == "string" then continuation = token end
			end
		end
	end

	---@type yt.PlaylistPage
	local page = { items = items, continuation = continuation }
	if type(header) == "table" then
		if type(header.playlistId) == "string" then page.id = header.playlistId end
		page.title = textOf(header.title)
		local owner = header.ownerText or header.shortBylineText or header.longBylineText
		page.channel = textOf(owner)
		if page.channel == nil or page.channel == "" then
			-- Album playlists have no ownerText; their subtitle reads "Artist • Album".
			local subtitle = textOf(header.subtitle)
			if subtitle ~= nil then
				local artist = subtitle:match("^(.-)%s+•%s+")
				page.channel = artist or subtitle
			end
		end
		local bannerThumb = dig(header, "playlistHeaderBanner", "heroPlaylistThumbnailRenderer", "thumbnail")
		local cinematicThumb = dig(header, "cinematicContainer", "cinematicContainerRenderer", "backgroundImageConfig", "thumbnail")
			or dig(header, "cinematicContainer", "backgroundImageConfig", "thumbnail")
		page.thumbnail = largestThumbnail(bannerThumb) or largestThumbnail(header.thumbnail) or largestThumbnail(cinematicThumb)
	elseif type(response.metadata) == "table" then
		local metadata = response.metadata.playlistMetadataRenderer
		if type(metadata) == "table" then page.title = textOf(metadata.title) end
	end
	return page
end

--- Parses the auto-generated `Provided to YouTube by ...` description into the track's music
--- metadata, or returns nil when the video is not such an upload.
---@param description string?
---@return yt.Music?
function Innertube.parseMusic(description)
	if type(description) ~= "string" then return nil end
	if description:match("^%s*Provided to YouTube by") == nil then return nil end

	local lines = {} ---@type string[]
	for line in (description .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end

	local titleIndex, title, artist = nil, nil, nil
	for i = 2, #lines do
		local line = lines[i]:match("^%s*(.-)%s*$") or ""
		if line ~= "" then
			local left, right = line:match("^(.-)%s+·%s+(.+)$")
			if left ~= nil and right ~= nil then
				left = left:match("^%s*(.-)%s*$") or ""
				right = right:match("^%s*(.-)%s*$") or ""
				if left ~= "" and right ~= "" and not line:match("^℗") and not line:match("^Released on:") then
					title, artist, titleIndex = left, right, i
					break
				end
			end
		end
	end
	if title == nil or artist == nil then return nil end

	local album = nil ---@type string?
	for i = (titleIndex or 2) + 1, #lines do
		local line = lines[i]:match("^%s*(.-)%s*$") or ""
		if line ~= "" then
			if line:match("^℗") or line:match("^Released on:") or line:lower():find("auto-generated by youtube", 1, true) then
				break
			end
			album = line
			break
		end
	end

	local year = nil ---@type number?
	for _, line in ipairs(lines) do
		local found = line:match("℗%s*(%d%d%d%d)")
		if found ~= nil then
			year = tonumber(found)
			break
		end
	end
	if year == nil then
		local found = description:match("Released on:%s*(%d%d%d%d)")
		if found ~= nil then year = tonumber(found) end
	end

	return { title = title, artist = artist, album = album, year = year }
end

---@param value any
---@return string?
local function datePrefix(value)
	if type(value) ~= "string" then return nil end
	return value:match("^(%d%d%d%d%-%d%d%-%d%d)")
end

---@param response yt.PlayerResponse
---@return string?
local function uploadDateOf(response)
	local microformat = response.microformat
	local player = microformat and microformat.playerMicroformatRenderer
	if player == nil then return nil end
	return datePrefix(player.uploadDate) or datePrefix(player.publishDate)
end

--- The metadata fields `info` exposes, from one player response.
---@param response yt.PlayerResponse
---@return yt.VideoInfoFields
function Innertube.parseVideoInfo(response)
	local details = response.videoDetails or {}
	local author = type(details.author) == "string" and details.author or nil
	local description = type(details.shortDescription) == "string" and details.shortDescription or nil
	local fields = {
		title = type(details.title) == "string" and details.title or nil,
		author = author,
		channel = author,
		duration = tonumber(details.lengthSeconds),
		description = description,
		uploadDate = uploadDateOf(response),
		thumbnail = largestThumbnail(details.thumbnail),
		music = Innertube.parseMusic(description)
	}
	if fields.uploadDate == nil and description ~= nil then
		local released = description:match("Released on:%s*(%d%d%d%d%-%d%d%-%d%d)")
		if released ~= nil then fields.uploadDate = released end
	end
	return fields
end

return Innertube
