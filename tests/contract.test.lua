-- Offline contract checks: parsing recorded YouTube responses, music metadata, and the two
-- remuxers against small real audio fixtures. Fixtures are trimmed recordings kept in
-- tests/fixtures; no test here touches the network.
local test = require("lde-test")
local fs = require("fs")
local json = require("json")
local yt = require("yt")
local Innertube = require("yt.innertube")
local Mp4 = require("yt.mp4")
local Ogg = require("yt.ogg")

---@param name string
---@return string
local function fixture(name)
	for _, dir in ipairs({ "tests/fixtures", "fixtures", "../tests/fixtures" }) do
		local path = dir .. "/" .. name
		if fs.exists(path) then return path end
	end
	error("fixture not found: " .. name)
end

---@param name string
---@return any
local function fixtureJson(name)
	local content = assert(fs.read(fixture(name)))
	return json.decode(content):unpack()
end

test.it("parses search results for videos and playlists, including continuations", function()
	local videos = assert(Innertube.parseSearch(fixtureJson("search-videos.json")))
	test.equal(#videos.items, 2)
	local video = assert(videos.items[1])
	test.equal(video.kind, "video")
	test.equal(video.id, "6i01tOMgBDU")
	test.equal(video.title, "Ashnikko - Daisy (Official Music Video)")
	test.equal(video.channel, "Ashnikko")
	test.equal(video.channelId, "UCprhwr86ckrMC2q9jX8qMnw")
	test.equal(video.duration, 150)
	test.equal(video.published, "6 years ago")
	local thumbnail = assert(video.thumbnail)
	test.truthy(thumbnail:find("hq720.jpg", 1, true))
	test.truthy(videos.continuation)

	local nextPage = assert(Innertube.parseSearch(fixtureJson("search-videos-next.json")))
	test.equal(#nextPage.items, 2)
	local nextVideo = assert(nextPage.items[1])
	test.equal(nextVideo.kind, "video")
	test.truthy(nextPage.continuation)

	local playlists = assert(Innertube.parseSearch(fixtureJson("search-playlists.json")))
	test.equal(#playlists.items, 2)
	local playlist = assert(playlists.items[1])
	test.equal(playlist.kind, "playlist")
	test.equal(playlist.id, "PLN6T_Dd3jcTepGpcQEBvLsgSl8sQUqPcj")
	test.equal(playlist.title, "Demidevil (Special Deluxe Edition)")
	test.equal(playlist.channel, "Kholz Readz")
	test.equal(playlist.videoCount, 34)
	test.truthy(playlist.thumbnail)
end)

test.it("parses playlist pages, continuations and album headers", function()
	local first = assert(Innertube.parsePlaylistPage(fixtureJson("playlist-first.json")))
	test.equal(first.id, "PLN6T_Dd3jcTepGpcQEBvLsgSl8sQUqPcj")
	test.equal(first.title, "Demidevil (Special Deluxe Edition)")
	test.equal(first.channel, "Kholz Readz")
	test.truthy(first.thumbnail)
	test.equal(#first.items, 2)
	local firstItem = assert(first.items[1])
	test.equal(firstItem.id, "hUE1e8rSCXY")
	test.equal(firstItem.title, "Daisy")
	test.equal(firstItem.channel, "Ashnikko")
	test.equal(firstItem.duration, 147)
	test.equal(firstItem.index, 1)
	test.truthy(first.continuation)

	local nextPage = assert(Innertube.parsePlaylistPage(fixtureJson("playlist-next.json")))
	test.equal(#nextPage.items, 2)
	local nextItem = assert(nextPage.items[1])
	test.equal(nextItem.index, 21)
	test.equal(nextItem.title, "Ashnikko - Maggots (Live) | Vevo Studio Performance")
	test.equal(nextPage.continuation, nil)

	local album = assert(Innertube.parsePlaylistPage(fixtureJson("playlist-album.json")))
	test.equal(album.id, "OLAK5uy_lKEnVrGq5kl3jn2thUrIX46w4ard15MJ0")
	test.equal(album.title, "Album - DEMIDEVIL")
	test.equal(album.channel, "Ashnikko")
	test.truthy(album.thumbnail)
	test.equal(#album.items, 2)

	test.equal(yt.playlistId("https://www.youtube.com/playlist?list=PLN6T_Dd3jcTepGpcQEBvLsgSl8sQUqPcj"), "PLN6T_Dd3jcTepGpcQEBvLsgSl8sQUqPcj")
	test.equal(yt.playlistId("OLAK5uy_lKEnVrGq5kl3jn2thUrIX46w4ard15MJ0"), "OLAK5uy_lKEnVrGq5kl3jn2thUrIX46w4ard15MJ0")
	test.equal(yt.playlistId("https://example.com/"), nil)
end)

-- Recorded player responses (visionos client): HtVdAasjOgU is age-gated, 13nR-KvxXU8 private,
-- EHdNOey7cmU "not available" and aaaaaaaaaaa does not exist. The bot check could not be
-- triggered on demand; its fixture has the wording YouTube sends when it asks for a sign-in.
test.it("classifies why a player response refuses to play", function()
	for name, kind in pairs({
		["player-age-restricted.json"] = "age_restricted",
		["player-private.json"] = "private",
		["player-unavailable.json"] = "unavailable",
		["player-not-available.json"] = "unavailable",
		["player-bot-check.json"] = "bot_check"
	}) do
		test.equal(Innertube.playabilityKind(fixtureJson(name).playabilityStatus), kind)
	end
	test.equal(Innertube.playabilityKind(fixtureJson("player-metadata.json").playabilityStatus or {}), nil)
	test.equal(Innertube.playabilityKind({ status = "OK" }), nil)
end)

test.it("extracts description, channel, thumbnail, upload date and music metadata", function()
	local fields = Innertube.parseVideoInfo(fixtureJson("player-music.json"))
	test.equal(fields.title, "Daisy")
	test.equal(fields.channel, "Ashnikko - Topic")
	test.equal(fields.duration, 146)
	local description = assert(fields.description)
	test.truthy(description:find("Provided to YouTube by Parlophone UK", 1, true))
	test.equal(fields.thumbnail, "https://i.ytimg.com/vi/oYXVYiEV40I/hq720.jpg")
	test.equal(fields.uploadDate, nil)
	local music = assert(fields.music)
	test.equal(music.title, "Daisy")
	test.equal(music.artist, "Ashnikko")
	test.equal(music.album, "Daisy")
	test.equal(music.year, 2020)

	local metadata = Innertube.parseVideoInfo(fixtureJson("player-metadata.json"))
	test.equal(metadata.uploadDate, "2020-07-09")
	test.truthy(metadata.music)
	test.equal(Innertube.parseMusic("Just a normal description"), nil)
end)

test.it("remuxes a fragmented MP4 into a progressive MP4 with a sample table", function()
	local input = fixture("fragment.m4a")
	local output = os.tmpname() .. ".m4a"
	local ok, err = Mp4.remux(input, output)
	test.truthy(ok, tostring(err))
	local data = fs.read(output) or ""
	os.remove(output)
	test.truthy(data ~= "")

	-- Top-level layout: ftyp, moov, mdat. No fragment boxes or sidx survive.
	local pos, seen = 1, {}
	while pos <= #data do
		local size = 0
		for i = 0, 3 do size = size * 256 + (data:byte(pos + i) or 0) end
		local kind = data:sub(pos + 4, pos + 7)
		seen[#seen + 1] = kind
		test.truthy(size >= 8 and pos + size - 1 <= #data, "valid box " .. kind)
		if kind == "moov" then
			local moov = data:sub(pos, pos + size - 1)
			test.truthy(moov:find("esds", 1, true), "stsd/esds preserved")
			test.truthy(moov:find("mp4a", 1, true))
			test.equal(moov:find("mvex", 1, true), nil, "mvex dropped")
		end
		pos = pos + size
	end
	test.equal(table.concat(seen, ","), "ftyp,moov,mdat")

	-- Locate stbl tables and check the 40 samples and their 1024-tick duration.
	local function be32(s, at)
		return (s:byte(at) or 0) * 16777216 + (s:byte(at + 1) or 0) * 65536
			+ (s:byte(at + 2) or 0) * 256 + (s:byte(at + 3) or 0)
	end
	local function findBox(buf, kind, from)
		local at = from or 1
		while at + 7 <= #buf do
			local size = be32(buf, at)
			if buf:sub(at + 4, at + 7) == kind then return at, size end
			if size < 8 then return nil end
			at = at + size
		end
		return nil
	end
	local stblType = data:find("stbl", 1, true)
	test.truthy(stblType, "stbl box found")
	local stblAt = assert(stblType) - 4
	local stblSize = be32(data, stblAt)
	local stbl = data:sub(stblAt, stblAt + stblSize - 1)
	local sttsAt = assert(findBox(stbl, "stts", 9))
	test.equal(be32(stbl, sttsAt + 12), 1, "one stts entry")
	test.equal(be32(stbl, sttsAt + 16), 40, "40 samples share the duration")
	test.equal(be32(stbl, sttsAt + 20), 1024, "AAC frame duration")
	local stszAt = assert(findBox(stbl, "stsz", 9))
	test.equal(be32(stbl, stszAt + 16), 40, "40 sample sizes")
	local stscAt = assert(findBox(stbl, "stsc", 9))
	test.equal(be32(stbl, stscAt + 20), 40, "one chunk holds all 40 samples")
	local stcoAt = assert(findBox(stbl, "stco", 9))
	local chunkOffset = be32(stbl, stcoAt + 16)
	local mdat = data:find("mdat", 1, true) --[[@as number]]
	test.equal(chunkOffset, mdat + 3, "chunk starts at the mdat payload")
end)

test.it("remuxes WebM Opus into Ogg Opus with valid CRCs, granules and end trimming", function()
	local input = fixture("opus.webm")
	local output = os.tmpname() .. ".opus"
	local ok, err = Ogg.fromWebm(input, output)
	test.truthy(ok, tostring(err))
	local data = fs.read(output) or ""
	os.remove(output)
	test.truthy(data ~= "")

	-- Independent Ogg CRC-32 (non-reflected 0x04C11DB7).
	local bit = require("bit")
	---@type integer[]
	local crcTable = {}
	for i = 0, 255 do
		local r = bit.lshift(i, 24)
		for _ = 1, 8 do
			if bit.band(r, 0x80000000) ~= 0 then
				r = bit.bxor(bit.lshift(r, 1), 0x04C11DB7)
			else
				r = bit.lshift(r, 1)
			end
		end
		crcTable[i] = r
	end
	local function crcOf(page)
		local crc = 0
		for i = 1, #page do
			local byte = (i >= 23 and i <= 26) and 0 or (page:byte(i) or 0)
			crc = bit.bxor(bit.lshift(crc, 8), assert(crcTable[bit.bxor(bit.rshift(crc, 24), byte)]))
		end
		return crc % 4294967296
	end
	local function le32(s, at)
		return (s:byte(at) or 0) + (s:byte(at + 1) or 0) * 256 + (s:byte(at + 2) or 0) * 65536
			+ (s:byte(at + 3) or 0) * 16777216
	end
	local function le64(s, at)
		return le32(s, at) + le32(s, at + 4) * 4294967296
	end

	local pos, serial, pages = 1, nil, 0
	---@type string[]
	local packets = {}
	---@type { flags: number, granule: number, seq: number }[]
	local spine = {}
	while pos <= #data do
		test.equal(data:sub(pos, pos + 3), "OggS")
		local flags = data:byte(pos + 5) or 0
		local granule = le64(data, pos + 6)
		local pageSerial = le32(data, pos + 14)
		local seq = le32(data, pos + 18)
		local storedCrc = le32(data, pos + 22)
		local nseg = data:byte(pos + 26) or 0
		local segs = {}
		local bodySize = 0
		for i = 1, nseg do
			segs[i] = data:byte(pos + 26 + i) or 0
			bodySize = bodySize + segs[i]
		end
		local bodyOffset = 28 + nseg
		local page = data:sub(pos, pos + 27 + nseg + bodySize - 1)
		test.equal(storedCrc, crcOf(page))
		if serial == nil then serial = pageSerial end
		test.equal(pageSerial, serial)
		test.equal(seq, pages)
		pages += 1
		spine[#spine + 1] = { flags = flags, granule = granule, seq = seq }
		if pages == 1 then
			test.equal(flags, 2, "BOS on OpusHead")
			test.equal(granule, 0)
			test.equal(page:sub(bodyOffset, bodyOffset + 7), "OpusHead")
		elseif pages == 2 then
			test.equal(granule, 0)
			test.equal(page:sub(bodyOffset, bodyOffset + 7), "OpusTags")
		else
			local current = ""
			local at = bodyOffset
			for _, size in ipairs(segs) do
				current = current .. page:sub(at, at + size - 1)
				at = at + size
				if size < 255 then
					packets[#packets + 1] = current
					current = ""
				end
			end
		end
		pos = pos + 27 + nseg + bodySize
	end
	test.equal(pages, 4, "headers plus at least two audio pages")
	test.equal(#spine, pages)
	local firstPage = assert(spine[1])
	test.equal(firstPage.flags, 2)
	local tagsPage = assert(spine[2])
	test.equal(tagsPage.flags, 0)
	test.equal(#packets, 21)
	local firstPacket = assert(packets[1])
	local lastPacket = assert(packets[#packets])
	test.equal(#firstPacket, 3)
	test.truthy(#lastPacket > 100)
	local last = assert(spine[#spine])
	test.equal(bit.band(last.flags, 4), 4, "EOS on the final page")
	-- 21 packets of 20 ms (960 samples), pre-skip 312 in OpusHead, 382 samples end trim.
	test.equal(last.granule, 21 * 960 - 382)
	local beforeLast = assert(spine[#spine - 1])
	test.truthy(beforeLast.granule < last.granule)
	for i = 3, #spine - 1 do
		local current = assert(spine[i])
		local previous = assert(spine[i - 1])
		test.truthy(current.granule > previous.granule)
	end
end)
