-- Turns a fragmented MP4 (one AAC audio track, as YouTube serves it) into a progressive MP4 with a
-- normal sample table, which treble and other players can read.
--
-- The fragments (moof/traf/trun) hold each sample's duration and size and point into the mdat
-- boxes that follow them. A progressive file has one moov before one mdat: stts/stsc/stsz
-- describe the samples and stco points at the one chunk where they sit. The payloads are copied
-- verbatim in sample order, so stsd/esds (the AudioSpecificConfig) and the AAC access units stay
-- exactly as YouTube encoded them.
local bit = require("bit")

local Mp4 = {}

local band = bit.band
local TWO32 = 4294967296
local CHUNK = 64 * 1024

-- ────────────────────────────────────────────────────────────────
-- big-endian integers
-- ────────────────────────────────────────────────────────────────

---@param s string
---@param p number
---@return number?
local function be32(s, p)
	local a, b, c, d = s:byte(p, p + 3)
	if a == nil or b == nil or c == nil or d == nil then return nil end
	return ((a * 256 + b) * 256 + c) * 256 + d
end

---@param s string
---@param p number
---@return number?
local function be64(s, p)
	local hi, lo = be32(s, p), be32(s, p + 4)
	if hi == nil or lo == nil then return nil end
	return hi * TWO32 + lo
end

---@param value number?
---@return number?
local function signed32(value)
	if value == nil then return nil end
	return value >= 2147483648 and value - TWO32 or value
end

---@param value number
---@return string
local function u32(value)
	local v = math.floor(value) % TWO32
	return string.char(
		math.floor(v / 16777216) % 256,
		math.floor(v / 65536) % 256,
		math.floor(v / 256) % 256,
		v % 256
	)
end

---@param value number
---@return string
local function u64(value)
	local high = math.floor(value / TWO32)
	local low = value % TWO32
	return u32(high) .. u32(low)
end

-- ────────────────────────────────────────────────────────────────
-- boxes in a string
-- ────────────────────────────────────────────────────────────────

---@class Box
---@field kind string
---@field pos number # 1-based first byte
---@field body number # 1-based first byte of the body
---@field stop number # 1-based last byte
---@field size number

---@param data string
---@param pos number
---@param stop number
---@return Box?
local function readBox(data, pos, stop)
	if pos + 7 > stop then return nil end
	local size = be32(data, pos)
	local kind = data:sub(pos + 4, pos + 7)
	local header = 8
	if size == 1 then
		if pos + 15 > stop then return nil end
		size = be64(data, pos + 8)
		header = 16
	elseif size == 0 then
		size = stop - pos + 1
	end
	if size == nil or size < header or pos + size - 1 > stop then return nil end
	return { kind = kind, pos = pos, body = pos + header, stop = pos + size - 1, size = size }
end

---@param data string
---@param from number
---@param stop number
---@return fun(): Box?
local function boxes(data, from, stop)
	local pos = from
	return function()
		if pos > stop then return nil end
		local box = readBox(data, pos, stop)
		if box == nil then
			pos = stop + 1
			return nil
		end
		pos = box.stop + 1
		return box
	end
end

---@param kind string
---@param body string
---@return string
local function makeBox(kind, body)
	return u32(8 + #body) .. kind .. body
end

---@param s string
---@param p number
---@return number?
local function u24(s, p)
	local a, b, c = s:byte(p, p + 2)
	if a == nil or b == nil or c == nil then return nil end
	return (a * 256 + b) * 256 + c
end

-- ────────────────────────────────────────────────────────────────
-- reading the input file
-- ────────────────────────────────────────────────────────────────

---@param file file*
---@param offset number
---@param count number
---@return string?
local function readAt(file, offset, count)
	if count <= 0 then return "" end
	if file:seek("set", offset) == nil then return nil end
	local data = file:read(count)
	if data == nil or #data < count then return nil end
	return data
end

---@class FileBox
---@field kind string
---@field offset number
---@field size number
---@field endOffset number

---@param file file*
---@param offset number
---@param limit number
---@return FileBox?
local function readFileBox(file, offset, limit)
	local header = readAt(file, offset, 8)
	if header == nil then return nil end
	local size = be32(header, 1)
	local kind = header:sub(5, 8)
	local headerSize = 8
	if size == 1 then
		local large = readAt(file, offset + 8, 8)
		if large == nil then return nil end
		size = be64(large, 1)
		headerSize = 16
	elseif size == 0 then
		size = limit - offset
	end
	if size == nil or size < headerSize or offset + size > limit then return nil end
	return { kind = kind, offset = offset, size = size, endOffset = offset + size }
end

-- ────────────────────────────────────────────────────────────────
-- track and movie headers
-- ────────────────────────────────────────────────────────────────

---@param data string
---@param box Box
---@return number?
local function mdhdTimescale(data, box)
	local version = data:byte(box.body) or 0
	if version == 1 then return be32(data, box.body + 20) end
	return be32(data, box.body + 12)
end

---@param data string
---@param box Box
---@return number?
local function tkhdTrackId(data, box)
	local version = data:byte(box.body) or 0
	if version == 1 then return be32(data, box.body + 20) end
	return be32(data, box.body + 12)
end

---@param data string
---@param box Box
---@return number?
local function mvhdTimescale(data, box)
	local version = data:byte(box.body) or 0
	if version == 1 then return be32(data, box.body + 20) end
	return be32(data, box.body + 12)
end

---@class TrexDefaults
---@field duration number?
---@field size number?

---@class MoovInfo
---@field movieTimescale number
---@field trackId number?
---@field mediaTimescale number?
---@field trex table<number, TrexDefaults>

---@param data string
---@return MoovInfo?
local function scanMoov(data)
	local moov = readBox(data, 1, #data)
	if moov == nil or moov.kind ~= "moov" then return nil end

	---@type MoovInfo
	local info = { movieTimescale = 0, trackId = nil, mediaTimescale = nil, trex = {} }
	for box in boxes(data, moov.body, moov.stop) do
		if box.kind == "mvhd" then
			info.movieTimescale = mvhdTimescale(data, box) or 0
		elseif box.kind == "mvex" then
			for child in boxes(data, box.body, box.stop) do
				if child.kind == "trex" then
					local id = be32(data, child.body + 4)
					if id ~= nil then
						info.trex[id] = {
							duration = be32(data, child.body + 12),
							size = be32(data, child.body + 16)
						}
					end
				end
			end
		elseif box.kind == "trak" then
			local trackId, timescale, handler = nil, nil, nil
			for child in boxes(data, box.body, box.stop) do
				if child.kind == "tkhd" then
					trackId = tkhdTrackId(data, child)
				elseif child.kind == "mdia" then
					for inner in boxes(data, child.body, child.stop) do
						if inner.kind == "mdhd" then
							timescale = mdhdTimescale(data, inner)
						elseif inner.kind == "hdlr" then
							handler = data:sub(inner.body + 8, inner.body + 11)
						end
					end
				end
			end
			if info.trackId == nil and handler == "soun" and trackId ~= nil then
				info.trackId = trackId
				info.mediaTimescale = timescale
			end
		end
	end
	return info
end

---@param data string
---@param trak Box
---@return number?
local function trakId(data, trak)
	for child in boxes(data, trak.body, trak.stop) do
		if child.kind == "tkhd" then return tkhdTrackId(data, child) end
	end
	return nil
end

-- ────────────────────────────────────────────────────────────────
-- fragments (moof/traf/tfhd/trun)
-- ────────────────────────────────────────────────────────────────

---@class SampleRun
---@field offset number # Absolute byte offset in the input file
---@field bytes number

---@param data string
---@param fileOffset number
---@param trackId number
---@param trex table<number, TrexDefaults>
---@param sizes number[]
---@param durations number[]
---@param runs SampleRun[]
---@return boolean? ok
---@return string? err
local function parseMoof(data, fileOffset, trackId, trex, sizes, durations, runs)
	local moof = readBox(data, 1, #data)
	if moof == nil or moof.kind ~= "moof" then return nil, "malformed moof box" end

	for box in boxes(data, moof.body, moof.stop) do
		if box.kind == "traf" then
			---@type Box?
			local tfhd = nil
			for child in boxes(data, box.body, box.stop) do
				if child.kind == "tfhd" then
					tfhd = child
					break
				end
			end
			if tfhd ~= nil then
				local flags = u24(data, tfhd.body + 1) or 0
				local pos = tfhd.body + 4
				local id = be32(data, pos) or 0
				pos += 4
				local baseOffset = nil ---@type number?
				local hasBase = false
				local defaultDuration = nil ---@type number?
				local defaultSize = nil ---@type number?
				if band(flags, 0x1) ~= 0 then
					baseOffset = be64(data, pos)
					hasBase = true
					pos += 8
				end
				if band(flags, 0x2) ~= 0 then pos += 4 end
				if band(flags, 0x8) ~= 0 then
					defaultDuration = be32(data, pos)
					pos += 4
				end
				if band(flags, 0x10) ~= 0 then
					defaultSize = be32(data, pos)
					pos += 4
				end
				if band(flags, 0x20) ~= 0 then pos += 4 end

				if id == trackId then
					local defaults = trex[id] or {}
					local sampleDuration = defaultDuration or defaults.duration
					local sampleSize = defaultSize or defaults.size
					local base = hasBase and baseOffset or fileOffset
					local cursor = nil ---@type number?
					for child in boxes(data, box.body, box.stop) do
						if child.kind == "trun" then
							local tflags = u24(data, child.body + 1) or 0
							local p = child.body + 4
							local count = be32(data, p) or 0
							p += 4
							local dataOffset = nil ---@type number?
							if band(tflags, 0x1) ~= 0 then
								dataOffset = signed32(be32(data, p))
								p += 4
							end
							if band(tflags, 0x4) ~= 0 then p += 4 end

							local start = nil ---@type number?
							if dataOffset ~= nil and base ~= nil then
								start = base + dataOffset
							elseif cursor ~= nil then
								start = cursor
							end
							if start == nil then return nil, "trun has no sample data offset" end

							local bytes = 0
							for _ = 1, count do
								local duration = sampleDuration
								local size = sampleSize
								if band(tflags, 0x100) ~= 0 then
									duration = be32(data, p)
									p += 4
								end
								if band(tflags, 0x200) ~= 0 then
									size = be32(data, p)
									p += 4
								end
								if band(tflags, 0x400) ~= 0 then p += 4 end
								if band(tflags, 0x800) ~= 0 then p += 4 end
								if duration == nil or size == nil then
									return nil, "fragment sample has no duration or size"
								end
								sizes[#sizes + 1] = size
								durations[#durations + 1] = duration
								bytes += size
							end
							if count > 0 then
								runs[#runs + 1] = { offset = start, bytes = bytes }
								cursor = start + bytes
							end
						end
					end
				end
			end
		end
	end
	return true
end

-- ────────────────────────────────────────────────────────────────
-- rewriting moov
-- ────────────────────────────────────────────────────────────────

---@class Tables
---@field stts string
---@field stsc string
---@field stsz string
---@field stco string

---@class PatchContext
---@field trackId number
---@field mediaDuration number
---@field movieDuration number
---@field tables Tables?

---@param boxBytes string
---@param duration number
---@return string? patched
---@return string? err
local function replaceDuration(boxBytes, duration)
	local ofType = boxBytes:sub(5, 8)
	local header = be32(boxBytes, 1) == 1 and 16 or 8
	local body = header + 1
	local version = boxBytes:byte(body) or 0
	local relative
	if ofType == "tkhd" then
		relative = version == 1 and 28 or 20
	else
		relative = version == 1 and 24 or 16
	end
	local at = body + relative
	if version == 1 then
		return boxBytes:sub(1, at - 1) .. u64(duration) .. boxBytes:sub(at + 8)
	end
	if duration > 4294967295 then return nil, "duration does not fit a 32-bit header" end
	return boxBytes:sub(1, at - 1) .. u32(duration) .. boxBytes:sub(at + 4)
end

local DROPPED_TABLES = {
	stts = true,
	stsc = true,
	stsz = true,
	stco = true,
	co64 = true,
	stss = true,
	stz2 = true
}

---@param stblBytes string
---@param tables Tables
---@return string? box
---@return string? err
local function rewriteStbl(stblBytes, tables)
	local stbl = readBox(stblBytes, 1, #stblBytes)
	if stbl == nil then return nil, "malformed stbl box" end
	local parts = {}
	for child in boxes(stblBytes, stbl.body, stbl.stop) do
		if not DROPPED_TABLES[child.kind] then
			parts[#parts + 1] = stblBytes:sub(child.pos, child.stop)
		end
	end
	parts[#parts + 1] = tables.stts
	parts[#parts + 1] = tables.stsc
	parts[#parts + 1] = tables.stsz
	parts[#parts + 1] = tables.stco
	return makeBox("stbl", table.concat(parts))
end

---@param data string
---@param box Box
---@param ctx PatchContext
---@return string? box
---@return string? err
local function rewriteMinf(data, box, ctx)
	local tables = ctx.tables
	if tables == nil then return nil, "missing sample tables" end
	local parts = {}
	for child in boxes(data, box.body, box.stop) do
		if child.kind == "stbl" then
			local rewritten, err = rewriteStbl(data:sub(child.pos, child.stop), tables)
			if rewritten == nil then return nil, err end
			parts[#parts + 1] = rewritten
		else
			parts[#parts + 1] = data:sub(child.pos, child.stop)
		end
	end
	return makeBox("minf", table.concat(parts))
end

---@param data string
---@param box Box
---@param ctx PatchContext
---@return string? box
---@return string? err
local function rewriteMdia(data, box, ctx)
	local parts = {}
	for child in boxes(data, box.body, box.stop) do
		local raw = data:sub(child.pos, child.stop)
		if child.kind == "mdhd" then
			local patched, err = replaceDuration(raw, ctx.mediaDuration)
			if patched == nil then return nil, err end
			parts[#parts + 1] = patched
		elseif child.kind == "minf" then
			local patched, err = rewriteMinf(data, child, ctx)
			if patched == nil then return nil, err end
			parts[#parts + 1] = patched
		else
			parts[#parts + 1] = raw
		end
	end
	return makeBox("mdia", table.concat(parts))
end

---@param data string
---@param box Box
---@param ctx PatchContext
---@return string? box
---@return string? err
local function rewriteTrak(data, box, ctx)
	local parts = {}
	for child in boxes(data, box.body, box.stop) do
		local raw = data:sub(child.pos, child.stop)
		if child.kind == "tkhd" then
			local patched, err = replaceDuration(raw, ctx.movieDuration)
			if patched == nil then return nil, err end
			parts[#parts + 1] = patched
		elseif child.kind == "mdia" then
			local patched, err = rewriteMdia(data, child, ctx)
			if patched == nil then return nil, err end
			parts[#parts + 1] = patched
		else
			parts[#parts + 1] = raw
		end
	end
	return makeBox("trak", table.concat(parts))
end

---@param data string
---@param ctx PatchContext
---@return string? box
---@return string? err
local function rewriteMoov(data, ctx)
	local moov = readBox(data, 1, #data)
	if moov == nil or moov.kind ~= "moov" then return nil, "malformed moov box" end
	local parts = {}
	for box in boxes(data, moov.body, moov.stop) do
		local raw = data:sub(box.pos, box.stop)
		if box.kind == "mvex" then
			-- progressive files carry no fragment defaults
		elseif box.kind == "mvhd" then
			local patched, err = replaceDuration(raw, ctx.movieDuration)
			if patched == nil then return nil, err end
			parts[#parts + 1] = patched
		elseif box.kind == "trak" then
			if trakId(data, box) == ctx.trackId then
				local patched, err = rewriteTrak(data, box, ctx)
				if patched == nil then return nil, err end
				parts[#parts + 1] = patched
			end
		else
			parts[#parts + 1] = raw
		end
	end
	return makeBox("moov", table.concat(parts))
end

---@param sizes number[]
---@param durations number[]
---@param dataOffset number
---@param wide boolean
---@return Tables
local function buildTables(sizes, durations, dataOffset, wide)
	---@type { count: number, delta: number }[]
	local entries = {}
	for _, duration in ipairs(durations) do
		local last = entries[#entries]
		if last ~= nil and last.delta == duration then
			last.count += 1
		else
			entries[#entries + 1] = { count = 1, delta = duration }
		end
	end
	local sttsParts = { "\0\0\0\0", u32(#entries) }
	for _, entry in ipairs(entries) do
		sttsParts[#sttsParts + 1] = u32(entry.count)
		sttsParts[#sttsParts + 1] = u32(entry.delta)
	end
	local stts = makeBox("stts", table.concat(sttsParts))

	-- All samples sit contiguously in the one mdat as a single chunk.
	local stsc = makeBox("stsc", "\0\0\0\0" .. u32(1) .. u32(1) .. u32(#sizes) .. u32(1))

	local stszParts = { "\0\0\0\0", u32(0), u32(#sizes) }
	for _, size in ipairs(sizes) do stszParts[#stszParts + 1] = u32(size) end
	local stsz = makeBox("stsz", table.concat(stszParts))

	local offsetBytes = wide and u64(dataOffset) or u32(dataOffset)
	local stco = makeBox(wide and "co64" or "stco", "\0\0\0\0" .. u32(1) .. offsetBytes)
	return { stts = stts, stsc = stsc, stsz = stsz, stco = stco }
end

--- Converts `inputPath` (fragmented MP4 with one AAC track) into a progressive MP4 at
--- `outputPath`. Returns true, or nil and an error message.
---@param inputPath string
---@param outputPath string
---@return boolean? ok
---@return string? err
function Mp4.remux(inputPath, outputPath)
	local inFile, openErr = io.open(inputPath, "rb")
	if inFile == nil then return nil, openErr end
	local outFile = nil ---@type file*

	local ok, result, message = pcall(function()
		local fileSize = inFile:seek("end")
		if fileSize == nil then return nil, "could not measure " .. inputPath end

		local ftypData = nil ---@type string?
		local moovData = nil ---@type string?
		---@type { offset: number, size: number }[]
		local fragments = {}
		local offset = 0
		while offset < fileSize do
			local box = readFileBox(inFile, offset, fileSize)
			if box == nil then return nil, "malformed MP4 box at " .. offset end
			if box.kind == "ftyp" then
				ftypData = readAt(inFile, box.offset, box.size)
				if ftypData == nil then return nil, "could not read ftyp box" end
			elseif box.kind == "moov" then
				moovData = readAt(inFile, box.offset, box.size)
				if moovData == nil then return nil, "could not read moov box" end
			elseif box.kind == "moof" then
				fragments[#fragments + 1] = { offset = box.offset, size = box.size }
			end
			offset = box.endOffset
		end
		if ftypData == nil then return nil, "fragmented MP4 has no ftyp box" end
		if moovData == nil then return nil, "fragmented MP4 has no moov box" end

		local info = scanMoov(moovData)
		if info == nil then return nil, "malformed moov box" end
		if info.trackId == nil or info.mediaTimescale == nil or info.mediaTimescale == 0 then
			return nil, "fragmented MP4 has no audio track"
		end
		if info.movieTimescale == 0 then info.movieTimescale = info.mediaTimescale end

		local sizes = {} ---@type number[]
		local durations = {} ---@type number[]
		local runs = {} ---@type SampleRun[]
		for _, fragment in ipairs(fragments) do
			local data = readAt(inFile, fragment.offset, fragment.size)
			if data == nil then return nil, "could not read moof box" end
			local parsed, err = parseMoof(data, fragment.offset, info.trackId, info.trex, sizes, durations, runs)
			if parsed == nil then return nil, err end
		end
		if #sizes == 0 then return nil, "fragmented MP4 has no audio samples" end

		local mediaDuration = 0
		local payloadSize = 0
		for i = 1, #durations do mediaDuration += durations[i] end
		for i = 1, #sizes do payloadSize += sizes[i] end
		local movieDuration = math.floor(mediaDuration * info.movieTimescale / info.mediaTimescale + 0.5)

		local mdatHeaderSize = payloadSize + 8 > 4294967295 and 16 or 8
		---@type PatchContext
		local ctx = {
			trackId = info.trackId,
			mediaDuration = mediaDuration,
			movieDuration = movieDuration,
			tables = nil
		}

		---@param dataOffset number
		---@param wide boolean
		---@return string? moov
		---@return string? err
		local function buildMoovFor(dataOffset, wide)
			ctx.tables = buildTables(sizes, durations, dataOffset, wide)
			return rewriteMoov(moovData --[[@as string]] , ctx)
		end

		local wide = false
		local newMoov, err = buildMoovFor(0, false)
		if newMoov == nil then return nil, err end
		local dataOffset = #ftypData + #newMoov + mdatHeaderSize
		if dataOffset > 4294967295 then
			wide = true
			newMoov, err = buildMoovFor(0, true)
			if newMoov == nil then return nil, err end
			dataOffset = #ftypData + #newMoov + mdatHeaderSize
		end
		newMoov, err = buildMoovFor(dataOffset, wide)
		if newMoov == nil then return nil, err end
		dataOffset = #ftypData + #newMoov + mdatHeaderSize

		outFile, openErr = io.open(outputPath, "wb")
		if outFile == nil then return nil, openErr end

		local wrote, writeErr = outFile:write(ftypData, newMoov)
		if not wrote then return nil, writeErr or "could not write MP4 header" end
		local mdatHeader
		if mdatHeaderSize == 16 then
			mdatHeader = u32(1) .. "mdat" .. u64(payloadSize + 16)
		else
			mdatHeader = u32(payloadSize + 8) .. "mdat"
		end
		wrote, writeErr = outFile:write(mdatHeader)
		if not wrote then return nil, writeErr or "could not write mdat header" end

		local copied = 0
		for _, run in ipairs(runs) do
			if inFile:seek("set", run.offset) == nil then
				return nil, "could not seek to fragment sample data"
			end
			local remaining = run.bytes
			while remaining > 0 do
				local want = math.min(CHUNK, remaining)
				local chunk = inFile:read(want)
				if chunk == nil or #chunk < want then return nil, "truncated sample data in fragmented MP4" end
				wrote, writeErr = outFile:write(chunk)
				if not wrote then return nil, writeErr or "could not write sample data" end
				copied += want
				remaining -= want
			end
		end
		if copied ~= payloadSize then return nil, "sample data size does not match its tables" end

		local closed, closeErr = outFile:close()
		outFile = nil
		if not closed then return nil, closeErr or "could not finish writing the MP4" end
		return true
	end)

	if inFile ~= nil then inFile:close() end
	if outFile ~= nil then outFile:close() end
	if not ok then return nil, tostring(result) end
	return result, message
end

return Mp4
