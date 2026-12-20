-- Remuxes a WebM/Matroska file holding one Opus track into an Ogg Opus file, which libopusfile
-- (and so treble) can read. YouTube serves Opus as WebM, whose container beat cannot open.
--
-- OpusHead comes from the WebM CodecPrivate. Opus granule positions are sample counts, so the
-- durations come from each packet's TOC byte rather than WebM's millisecond timestamps (which
-- round and can leave a tiny gap between clusters). The last block's DiscardPadding becomes the
-- final page's end trimming; pre-skip is already inside OpusHead.
local bit = require("bit")

local Ogg = {}

local band, bxor, lshift, rshift = bit.band, bit.bxor, bit.lshift, bit.rshift

local TWO32 = 4294967296
local SERIAL = 0x5954 -- "YT" in little-endian bytes, fixed: a standalone file has one stream
local PAGE_BODY_TARGET = 4096
local BUFFER_SIZE = 64 * 1024

-- ────────────────────────────────────────────────────────────────
-- little-endian integers and Ogg CRC
-- ────────────────────────────────────────────────────────────────

---@param value number
---@return string
local function le32(value)
	local v = math.floor(value) % TWO32
	return string.char(v % 256, math.floor(v / 256) % 256, math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
end

---@param value number
---@return string
local function le64(value)
	local low = value % TWO32
	local high = math.floor(value / TWO32) % TWO32
	return le32(low) .. le32(high)
end

-- Ogg's CRC-32: polynomial 0x04C11DB7, not reflected, starting from zero.
local CRC = {}
for i = 0, 255 do
	local r = lshift(i, 24)
	for _ = 1, 8 do
		if band(r, 0x80000000) ~= 0 then
			r = bxor(lshift(r, 1), 0x04C11DB7)
		else
			r = lshift(r, 1)
		end
	end
	CRC[i] = r
end

---@param s string
---@return number
local function crcOf(s)
	local crc = 0
	for i = 1, #s do
		crc = bxor(lshift(crc, 8), CRC[bxor(rshift(crc, 24), s:byte(i) or 0)])
	end
	return crc
end

---@param segments number[]
---@param body string
---@param flags number
---@param granule number
---@param sequence number
---@return string? page
---@return string? err
local function buildPage(flags, granule, sequence, segments, body)
	if #segments > 255 then return nil, "Ogg page has too many segments" end
	local tableParts = {}
	for i = 1, #segments do tableParts[i] = string.char(segments[i]) end
	local page = "OggS" .. "\0" .. string.char(flags) .. le64(granule) .. le32(SERIAL) .. le32(sequence)
		.. "\0\0\0\0" .. string.char(#segments) .. table.concat(tableParts) .. body
	local crc = crcOf(page)
	return page:sub(1, 22) .. le32(crc) .. page:sub(27)
end

-- ────────────────────────────────────────────────────────────────
-- EBML vint helpers
-- ────────────────────────────────────────────────────────────────

---@param s string
---@param pos number # 1-based
---@param keepMarker boolean
---@return number? value
---@return number? nextPos
---@return boolean? unknown
local function readVint(s, pos, keepMarker)
	local first = s:byte(pos)
	if first == nil or first == 0 then return nil, nil, nil end
	local length = 1
	local mask = 0x80
	while band(first, mask) == 0 do
		length += 1
		mask = rshift(mask, 1)
		if length > 8 then return nil, nil, nil end
	end
	local value = keepMarker and first or band(first, mask - 1)
	local allOnes = (not keepMarker) and (band(first, mask - 1) == mask - 1)
	for i = 1, length - 1 do
		local byte = s:byte(pos + i)
		if byte == nil then return nil, nil, nil end
		if byte ~= 0xFF then allOnes = false end
		value = value * 256 + byte
	end
	return value, pos + length, allOnes
end

---@param s string
---@param from number
---@param stop number
---@return fun(): { id: number, body: number, stop: number }?
local function elementsIn(s, from, stop)
	local pos = from
	return function()
		if pos > stop then return nil end
		local id, nextPos = readVint(s, pos, true)
		if id == nil or nextPos == nil then return nil end
		local size, bodyStart, unknown = readVint(s, nextPos, false)
		if size == nil or bodyStart == nil or unknown then return nil end
		local bodyStop = bodyStart + size - 1
		if bodyStop > stop then return nil end
		local element = { id = id, body = bodyStart, stop = bodyStop }
		pos = bodyStop + 1
		return element
	end
end

---@param s string
---@param from number
---@param stop number
---@return number
local function uintOf(s, from, stop)
	local value = 0
	for i = from, stop do value = value * 256 + (s:byte(i) or 0) end
	return value
end

---@param s string
---@param from number
---@param stop number
---@return number
local function sintOf(s, from, stop)
	local value = uintOf(s, from, stop)
	local length = stop - from + 1
	if length > 0 and (s:byte(from) or 0) >= 0x80 then value = value - 2 ^ (8 * length) end
	return value
end

-- ────────────────────────────────────────────────────────────────
-- buffered file reader
-- ────────────────────────────────────────────────────────────────

---@class Reader
---@field file file*
---@field size number
---@field pos number
---@field buffer string
---@field bufferStart number
local Reader = {}
Reader.__index = Reader

---@param file file*
---@param size number
---@return Reader
local function newReader(file, size)
	return setmetatable({ file = file, size = size, pos = 0, buffer = "", bufferStart = 0 }, Reader)
end

---@param self Reader
---@param count number
---@return string?
function Reader:read(count)
	if count == 0 then return "" end
	if count < 0 or self.pos + count > self.size then return nil end
	local pieces = {}
	local need = count
	while need > 0 do
		local off = self.pos - self.bufferStart
		if self.buffer == "" or off < 0 or off >= #self.buffer then
			if self.file:seek("set", self.pos) == nil then return nil end
			local want = math.max(BUFFER_SIZE, need)
			local data = self.file:read(want)
			if data == nil or #data == 0 then return nil end
			self.buffer = data
			self.bufferStart = self.pos
			off = 0
		end
		local take = math.min(need, #self.buffer - off)
		if take <= 0 then return nil end
		pieces[#pieces + 1] = self.buffer:sub(off + 1, off + take)
		self.pos += take
		need -= take
	end
	if #pieces == 1 then return pieces[1] end
	return table.concat(pieces)
end

---@param self Reader
---@param count number
---@return boolean
function Reader:skip(count)
	if count < 0 or self.pos + count > self.size then return false end
	self.pos += count
	return true
end

---@class ElementHeader
---@field id number
---@field size number? # nil when the size is unknown
---@field dataStart number
---@field dataEnd number?

---@param reader Reader
---@param limit number
---@return ElementHeader?
local function readElement(reader, limit)
	if reader.pos >= limit then return nil end
	local firstString = reader:read(1)
	if firstString == nil then return nil end
	local first = firstString:byte(1) or 0
	if first == 0 then return nil end
	local idLength = 1
	local mask = 0x80
	while band(first, mask) == 0 do
		idLength += 1
		mask = rshift(mask, 1)
		if idLength > 4 then return nil end
	end
	local id = first
	if idLength > 1 then
		local rest = reader:read(idLength - 1)
		if rest == nil then return nil end
		for i = 1, #rest do id = id * 256 + (rest:byte(i) or 0) end
	end

	local sizeString = reader:read(1)
	if sizeString == nil then return nil end
	local sizeFirst = sizeString:byte(1) or 0
	if sizeFirst == 0 then return nil end
	local sizeLength = 1
	local sizeMask = 0x80
	while band(sizeFirst, sizeMask) == 0 do
		sizeLength += 1
		sizeMask = rshift(sizeMask, 1)
		if sizeLength > 8 then return nil end
	end
	local value = band(sizeFirst, sizeMask - 1)
	local allOnes = value == sizeMask - 1
	for _ = 2, sizeLength do
		local byteString = reader:read(1)
		if byteString == nil then return nil end
		local byte = byteString:byte(1) or 0
		if byte ~= 0xFF then allOnes = false end
		value = value * 256 + byte
	end
	local dataStart = reader.pos
	if allOnes then return { id = id, size = nil, dataStart = dataStart, dataEnd = nil } end
	local dataEnd = dataStart + value
	if dataEnd > limit then return nil end
	return { id = id, size = value, dataStart = dataStart, dataEnd = dataEnd }
end

-- ────────────────────────────────────────────────────────────────
-- WebM children
-- ────────────────────────────────────────────────────────────────

---@param payload string
---@return number? trackNumber
---@return string? codecPrivate
local function parseTracks(payload)
	for entry in elementsIn(payload, 1, #payload) do
		if entry.id == 0xAE then -- TrackEntry
			local number, codec, private = nil, nil, nil
			for field in elementsIn(payload, entry.body, entry.stop) do
				if field.id == 0xD7 then
					number = uintOf(payload, field.body, field.stop)
				elseif field.id == 0x86 then
					codec = payload:sub(field.body, field.stop)
				elseif field.id == 0x63A2 then
					private = payload:sub(field.body, field.stop)
				end
			end
			if codec == "A_OPUS" and number ~= nil and private ~= nil then return number, private end
		end
	end
	return nil, nil
end

---@param block string
---@param trackNumber number
---@return string[]? packets
---@return string? err
local function blockPackets(block, trackNumber)
	local number, pos = readVint(block, 1, false)
	if number == nil or pos == nil then return nil, "malformed block header" end
	if pos + 2 > #block then return nil, "truncated block header" end
	local flags = block:byte(pos + 2) or 0
	local dataStart = pos + 3
	if number ~= trackNumber then return {} end
	local lacing = band(flags, 0x06)
	if lacing == 0 then
		if dataStart > #block then return nil, "empty block" end
		return { block:sub(dataStart) }
	end
	local frameCount = (block:byte(dataStart) or 0) + 1
	local p = dataStart + 1
	local sizes = {}
	if lacing == 0x02 then -- Xiph lacing
		for i = 1, frameCount - 1 do
			local size = 0
			while true do
				local byte = block:byte(p)
				if byte == nil then return nil, "truncated Xiph lacing" end
				p += 1
				size += byte
				if byte < 255 then break end
			end
			sizes[i] = size
		end
	elseif lacing == 0x04 then -- fixed lacing
		local rest = #block - p + 1
		if rest < 0 or rest % frameCount ~= 0 then return nil, "invalid fixed lacing" end
		local size = rest / frameCount
		for i = 1, frameCount - 1 do sizes[i] = size end
	else -- EBML lacing
		local previous = nil
		for i = 1, frameCount - 1 do
			local raw, nextPos, unknown = readVint(block, p, false)
			if raw == nil or nextPos == nil or unknown then return nil, "truncated EBML lacing" end
			local length = nextPos - p
			p = nextPos
			local size
			if i == 1 then
				size = raw
			else
				size = (previous or 0) + raw - (2 ^ (7 * length - 1) - 1)
			end
			if size < 0 then return nil, "invalid EBML lacing size" end
			sizes[i] = size
			previous = size
		end
	end

	local packets = {}
	for i = 1, frameCount - 1 do
		local size = sizes[i]
		if size == nil then return nil, "missing laced packet size" end
		if p + size - 1 > #block then return nil, "truncated laced packet" end
		packets[i] = block:sub(p, p + size - 1)
		p += size
	end
	packets[frameCount] = block:sub(p)
	return packets
end

---@param payload string
---@return string? block
---@return number? discardPadding
local function parseBlockGroup(payload)
	local block, discard = nil, nil
	for field in elementsIn(payload, 1, #payload) do
		if field.id == 0xA1 then
			block = payload:sub(field.body, field.stop)
		elseif field.id == 0x75A2 then
			discard = sintOf(payload, field.body, field.stop)
		end
	end
	return block, discard
end

---@param packet string
---@return number? duration # Samples at 48 kHz
---@return string? err
local function opusPacketDuration(packet)
	if #packet == 0 then return nil, "empty Opus packet" end
	local toc = packet:byte(1) or 0
	local config = rshift(toc, 3)
	local code = band(toc, 0x03)
	local frame
	if config < 12 then
		local index = config % 4
		if index == 0 then
			frame = 480
		elseif index == 1 then
			frame = 960
		elseif index == 2 then
			frame = 1920
		else
			frame = 2880
		end
	elseif config < 16 then
		frame = config % 2 == 0 and 480 or 960
	else
		local index = config % 4
		if index == 0 then
			frame = 120
		elseif index == 1 then
			frame = 240
		elseif index == 2 then
			frame = 480
		else
			frame = 960
		end
	end
	local count
	if code == 0 then
		count = 1
	elseif code == 1 or code == 2 then
		count = 2
	else
		local second = packet:byte(2)
		if second == nil then return nil, "truncated Opus packet" end
		count = band(second, 0x3F)
		if count == 0 then return nil, "invalid Opus frame count" end
	end
	return frame * count, nil
end

-- ────────────────────────────────────────────────────────────────
-- WebM -> Ogg Opus
-- ────────────────────────────────────────────────────────────────

--- Converts `inputPath` (WebM/Matroska with one Opus track) into Ogg Opus at `outputPath`.
---@param inputPath string
---@param outputPath string
---@return boolean? ok
---@return string? err
function Ogg.fromWebm(inputPath, outputPath)
	local inFile, openErr = io.open(inputPath, "rb")
	if inFile == nil then return nil, openErr end
	local outFile = nil ---@type file*

	local ok, result, message = pcall(function()
		local fileSize = inFile:seek("end")
		if fileSize == nil then return nil, "could not measure " .. inputPath end
		local reader = newReader(inFile, fileSize)

		local trackNumber = nil ---@type number?
		local headerWritten = false
		local sequence = 0
		local decoded = 0
		local pendingEndTrim = nil ---@type number?
		local pendingPackets = {} ---@type string[]
		local pendingSegments = 0
		local pendingBodySize = 0
		local pendingDuration = 0

		---@param flags number
		---@param granule number
		---@param packets string[]
		---@return string? err
		local function writePage(flags, granule, packets)
			local segments = {} ---@type number[]
			local bodyParts = {} ---@type string[]
			for _, packet in ipairs(packets) do
				local remaining = #packet
				local at = 1
				while remaining >= 255 do
					segments[#segments + 1] = 255
					bodyParts[#bodyParts + 1] = packet:sub(at, at + 254)
					at += 255
					remaining -= 255
				end
				segments[#segments + 1] = remaining
				if remaining > 0 then bodyParts[#bodyParts + 1] = packet:sub(at, at + remaining - 1) end
			end
			local page, err = buildPage(flags, granule, sequence, segments, table.concat(bodyParts))
			if page == nil then return err end
			local wrote, writeErr = outFile:write(page)
			if not wrote then return writeErr or "could not write Ogg page" end
			sequence += 1
			return nil
		end

		---@param packet string
		---@return string? err
		local function addPacket(packet)
			local duration, err = opusPacketDuration(packet)
			if duration == nil then return err end
			local samples = duration + 0
			local newSegments = math.floor(#packet / 255) + 1
			if #pendingPackets > 0
				and (pendingSegments + newSegments > 255 or pendingBodySize + #packet > PAGE_BODY_TARGET)
			then
				local writeErr = writePage(0, decoded, pendingPackets)
				if writeErr ~= nil then return writeErr end
				pendingPackets = {}
				pendingSegments = 0
				pendingBodySize = 0
				pendingDuration = 0
			end
			if newSegments > 255 then return "Opus packet is too large for one Ogg page" end
			pendingPackets[#pendingPackets + 1] = packet
			pendingSegments += newSegments
			pendingBodySize += #packet
			pendingDuration += samples
			decoded += samples
			return nil
		end

		---@param block string
		---@param discardNs number?
		---@param selected number
		---@return string? err
		local function processBlock(block, discardNs, selected)
			local packets, err = blockPackets(block, selected)
			if packets == nil then return err end
			if #packets == 0 then return nil end
			-- Discard padding belongs to the end of the block; a later block supersedes it.
			pendingEndTrim = nil
			for _, packet in ipairs(packets) do
				local addErr = addPacket(packet)
				if addErr ~= nil then return addErr end
			end
			if discardNs ~= nil and discardNs > 0 then
				pendingEndTrim = math.floor(discardNs * 48 / 1000000 + 0.5)
			end
			return nil
		end

		---@param payload string
		---@return string? err
		local function startTracks(payload)
			local number, private = parseTracks(payload)
			if number == nil or private == nil then return "WebM has no Opus audio track" end
			if #private < 19 or private:sub(1, 8) ~= "OpusHead" then
				return "WebM Opus track has no OpusHead"
			end
			if trackNumber ~= nil then return nil end
			trackNumber = number
			outFile, openErr = io.open(outputPath, "wb")
			if outFile == nil then return openErr or "could not open the output file" end

			local headErr = writePage(0x02, 0, { private })
			if headErr ~= nil then return headErr end
			local vendor = "yt"
			local tags = "OpusTags" .. le32(#vendor) .. vendor .. le32(0)
			local tagsErr = writePage(0, 0, { tags })
			if tagsErr ~= nil then return tagsErr end
			headerWritten = true
			return nil
		end

		local sawSegment = false
		while reader.pos < fileSize do
			local top = readElement(reader, fileSize)
			if top == nil then return nil, "malformed EBML header" end
			if top.id == 0x18538067 then -- Segment
				sawSegment = true
				local segmentEnd = top.dataEnd or fileSize
				reader.pos = top.dataStart
				while reader.pos < segmentEnd do
					local child = readElement(reader, segmentEnd)
					if child == nil then break end
					if child.id == 0x1654AE6B then -- Tracks
						if child.size == nil then return nil, "WebM Tracks element has no size" end
						local payload = reader:read(child.size)
						if payload == nil then return nil, "truncated WebM Tracks" end
						local err = startTracks(payload)
						if err ~= nil then return nil, err end
					elseif child.id == 0x1F43B675 then -- Cluster
						if trackNumber == nil then return nil, "WebM has audio before its Tracks" end
						local clusterEnd = child.dataEnd or segmentEnd
						reader.pos = child.dataStart
						while reader.pos < clusterEnd do
							local entry = readElement(reader, clusterEnd)
							if entry == nil then break end
							if entry.id == 0xA3 then -- SimpleBlock
								if entry.size == nil then return nil, "WebM SimpleBlock has no size" end
								local payload = reader:read(entry.size)
								if payload == nil then return nil, "truncated WebM block" end
								local err = processBlock(payload, nil, trackNumber)
								if err ~= nil then return nil, err end
							elseif entry.id == 0xA0 then -- BlockGroup
								if entry.size == nil then return nil, "WebM BlockGroup has no size" end
								local payload = reader:read(entry.size)
								if payload == nil then return nil, "truncated WebM block group" end
								local block, discard = parseBlockGroup(payload)
								if block ~= nil then
									local err = processBlock(block, discard, trackNumber)
									if err ~= nil then return nil, err end
								end
							else
								if entry.size == nil then return nil, "unsupported WebM element with unknown size" end
								if not reader:skip(entry.size) then return nil, "truncated WebM cluster" end
							end
						end
					else
						if child.size == nil then return nil, "unsupported WebM element with unknown size" end
						if not reader:skip(child.size) then return nil, "truncated WebM segment" end
					end
				end
				reader.pos = segmentEnd
			else
				if top.size == nil then return nil, "unsupported EBML element with unknown size" end
				if not reader:skip(top.size) then return nil, "truncated EBML" end
			end
		end

		if not sawSegment then return nil, "not a WebM/Matroska file" end
		if not headerWritten then return nil, "WebM has no Opus audio track" end
		if #pendingPackets == 0 then return nil, "WebM has no Opus audio packets" end

		local endTrim = pendingEndTrim or 0
		if endTrim > pendingDuration or endTrim > decoded then
			return nil, "WebM end trimming exceeds its final packets"
		end
		local writeErr = writePage(0x04, decoded - endTrim, pendingPackets)
		if writeErr ~= nil then return nil, writeErr end
		pendingPackets = {}

		local closed, closeErr = outFile:close()
		outFile = nil
		if not closed then return nil, closeErr or "could not finish writing the Ogg file" end
		return true
	end)

	if inFile ~= nil then inFile:close() end
	if outFile ~= nil then outFile:close() end
	if not ok then return nil, tostring(result) end
	return result, message
end

return Ogg
