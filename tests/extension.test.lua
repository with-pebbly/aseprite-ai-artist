--------------------------------------------------------------------------------
-- Headless test harness for the Aseprite extension.
--
--   aseprite -b --script-param root=<repo> --script tests/extension.test.lua
--
-- Runs the real command handlers against a real sprite in batch mode, which is
-- the only way to prove the Lua side works without a human clicking in the UI.
-- CI runs it too (the `lua-handlers` job builds Aseprite's CLI variant), so
-- the last line is the verdict: Aseprite's Lua has no os.exit.
--------------------------------------------------------------------------------

local root = app.params["root"] or "."
dofile(root .. "/extension/ai-artist.lua")

local A = _G.AI_ARTIST
assert(A, "extension did not expose its command table")

local passed, failed = 0, 0
local failures = {}

local function check(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("  ok   " .. name)
  else
    failed = failed + 1
    local message = type(err) == "table" and (err.message or err.code) or tostring(err)
    failures[#failures + 1] = name .. ": " .. message
    print("  FAIL " .. name .. " — " .. message)
  end
end

--- Run `fn(sprite)` against a scratch sprite that is ALWAYS closed and always
--- restores the active document, even when an assertion inside it throws.
--- Without this, one new failing assertion strands app.sprite on a closed mock
--- and every later check fails for an unrelated reason.
local function withMockSprite(w, h, mode, fn)
  local previous = app.sprite
  local mock = Sprite(w, h, mode or ColorMode.RGB)
  app.sprite = mock
  local ok, err = pcall(fn, mock)
  pcall(function() mock:close() end)
  if previous then pcall(function() app.sprite = previous end) end
  if not ok then error(err, 0) end
end

local function call(cmd, args)
  local reply = A.handleCommand({ id = "t", cmd = cmd, args = args or {} })
  if not reply.ok then
    error((reply.error and reply.error.code or "?") .. ": " ..
          (reply.error and reply.error.message or "?"), 0)
  end
  return reply.data
end

local function assertEq(actual, expected, what)
  if actual ~= expected then
    error(what .. " expected " .. tostring(expected) .. ", got " .. tostring(actual), 0)
  end
end

print("aseprite-ai-artist extension tests (" .. A.version .. ")")

-- A sprite to work on. 16x16 keeps the pixel loops fast in CI.
local sprite = Sprite(16, 16, ColorMode.RGB)
app.sprite = sprite
sprite.palettes[1]:resize(4)
sprite.palettes[1]:setColor(0, Color{ r = 0, g = 0, b = 0, a = 0 })
sprite.palettes[1]:setColor(1, Color{ r = 255, g = 0, b = 77 })   -- pico8 red
sprite.palettes[1]:setColor(2, Color{ r = 41, g = 173, b = 255 }) -- pico8 blue
sprite.palettes[1]:setColor(3, Color{ r = 255, g = 241, b = 232 }) -- pico8 white

check("session.site reports the active sprite", function()
  local site = call("session.site")
  assert(site.sprite, "no active sprite reported")
  assertEq(site.sprite.width, 16, "width")
  assertEq(site.sprite.colorMode, "rgb", "colorMode")
end)

check("sprite.info returns layers, frames and palette", function()
  local info = call("sprite.info", { includePalette = true })
  assertEq(info.width, 16, "width")
  assertEq(info.frameCount, 1, "frameCount")
  assertEq(#info.layers, 1, "layer count")
  assertEq(#info.palette, 4, "palette size")
end)

check("unknown command fails loudly, not silently", function()
  local reply = A.handleCommand({ id = "t", cmd = "does.not.exist", args = {} })
  assert(reply.ok == false, "unknown command reported success")
  assertEq(reply.error.code, "unsupported_command", "error code")
end)

check("lua.run obeys the ASEPRITE_AI_ALLOW_LUA capability gate", function()
  local reply = A.handleCommand({ id = "t", cmd = "lua.run", args = { script = "return 7" } })
  -- Deterministic under both environments: a machine running this suite with
  -- the variable set must see the hatch open, and one without must see a
  -- refusal naming the switch — never a silent success through a closed gate.
  local value = os.getenv("ASEPRITE_AI_ALLOW_LUA")
  if value == "1" or value == "true" or value == "yes" then
    assert(reply.ok == true, "lua.run refused with the gate open")
    assertEq(reply.data.result, 7, "lua.run result")
  else
    assert(reply.ok == false, "lua.run ran with the gate closed")
    assertEq(reply.error.code, "unsupported_command", "error code")
    assert(string.find(reply.error.message, "ASEPRITE_AI_ALLOW_LUA", 1, true),
      "refusal names the switch")
  end
end)

check("draw.batch writes pixels and reports the count", function()
  local result = call("draw.batch", {
    ops = { { kind = "rect", color = "#ff004d", rect = { x = 2, y = 2, width = 6, height = 6 },
              fill = "#29adff" } },
    paletteLock = true,
  })
  assert(result.pixelsChanged > 0, "nothing was drawn")
  assertEq(result.opsApplied, 1, "opsApplied")
end)

check("drawn pixels read back at the right coordinates", function()
  local region = call("pixels.read", { region = { x = 0, y = 0, width = 16, height = 16 } })
  assertEq(region.width, 16, "region width")
  assertEq(#region.grid, 256, "grid length")
  -- (2,2) is the rect's top-left outline pixel.
  local idx = region.grid[2 * 16 + 2 + 1]
  assert(idx ~= 0, "expected an opaque pixel at (2,2)")
  assertEq(region.colors[idx + 1], "#ff004d", "outline colour at (2,2)")
  -- (4,4) is inside the fill.
  local inner = region.grid[4 * 16 + 4 + 1]
  assertEq(region.colors[inner + 1], "#29adff", "fill colour at (4,4)")
end)

check("palette lock snaps an off-palette colour and reports the move", function()
  local result = call("draw.batch", {
    ops = { { kind = "pixels", color = "#fe0150", points = { { x = 12, y = 12 } } } },
    paletteLock = true,
  })
  assertEq(#result.colorsSnapped, 1, "snap report length")
  assertEq(result.colorsSnapped[1].to, "#ff004d", "snapped target")
end)

check("palette lock can be turned off", function()
  call("draw.batch", {
    ops = { { kind = "pixels", color = "#123456", points = { { x = 14, y = 14 } } } },
    paletteLock = false,
  })
  local region = call("pixels.read", { region = { x = 14, y = 14, width = 1, height = 1 } })
  assertEq(region.colors[region.grid[1] + 1], "#123456", "unsnapped colour")
end)

check("layers can be created and listed in one batch", function()
  local result = call("layer.apply", {
    batch = {
      { op = "create", name = "outline" },
      { op = "create", name = "shading" },
      { op = "set", name = "shading", opacity = 200 },
    },
  })
  assertEq(result.applied, 3, "applied count")
  local names = {}
  for _, l in ipairs(result.layers) do names[l.name] = l end
  assert(names["outline"], "outline layer missing")
  assertEq(names["shading"].opacity, 200, "shading opacity")
end)

check("frames and tags round-trip", function()
  call("frame.apply", { op = "add", count = 3 })
  local frames = call("frame.apply", { op = "set_duration", durations = { 200, 80, 80, 200 } })
  assertEq(frames.frameCount, 4, "frame count")
  assertEq(frames.frames[1].durationMs, 200, "frame 1 duration")
  assertEq(frames.totalDurationMs, 560, "total duration")

  local tags = call("tag.apply", { op = "create", name = "idle", from = 1, to = 4,
                                   direction = "pingpong" })
  assertEq(#tags.tags, 1, "tag count")
  assertEq(tags.tags[1].name, "idle", "tag name")
  assertEq(tags.tags[1].frames, 4, "tag frame span")
end)

check("selection reports its pixel count", function()
  local sel = call("select.apply", { op = "rect", rect = { x = 0, y = 0, width = 4, height = 4 } })
  assertEq(sel.empty, false, "selection empty")
  assertEq(sel.pixelCount, 16, "selected pixels")
  call("select.apply", { op = "none" })
end)

check("recolor shade moves colours and reports the mapping", function()
  local result = call("recolor.apply", { op = "shade", amount = -0.3,
                                         clampToPalette = false, layer = "Layer 1", frame = 1 })
  assert(result.pixelsChanged > 0, "nothing recoloured")
  assert(#result.mapping > 0, "no mapping reported")
  for _, m in ipairs(result.mapping) do
    assert(m.from ~= m.to, "mapping entry did not change anything")
  end
end)

check("palette.stats finds off-palette colours", function()
  local stats = call("palette.stats")
  local found = false
  for _, entry in ipairs(stats.offPalette) do
    if entry.pixels > 0 then found = true end
  end
  assert(found, "expected the shaded pixels to be reported as off-palette")
end)

check("validate finds an untagged-animation problem when tags are removed", function()
  call("tag.apply", { op = "delete", name = "idle" })
  local report = call("validate.run", { checks = { "animation" } })
  local hit = false
  for _, f in ipairs(report.findings) do
    if f.check == "animation" and f.severity == "error" then hit = true end
  end
  assert(hit, "expected an animation error for untagged frames")
end)

check("transform flip is its own inverse", function()
  local before = call("pixels.read", { region = { x = 0, y = 0, width = 16, height = 16 } })
  call("transform.apply", { op = "flip", axis = "horizontal", layer = "Layer 1", frame = 1 })
  call("transform.apply", { op = "flip", axis = "horizontal", layer = "Layer 1", frame = 1 })
  local after = call("pixels.read", { region = { x = 0, y = 0, width = 16, height = 16 } })
  for i = 1, #before.grid do
    local a = before.colors[before.grid[i] + 1]
    local b = after.colors[after.grid[i] + 1]
    if a ~= b then error("pixel " .. i .. " changed: " .. tostring(a) .. " -> " .. tostring(b), 0) end
  end
end)

check("decoded JSON normalises to plain Lua, arrays included", function()
  -- Aseprite's json.decode returns userdata whose arrays yield nothing from
  -- pairs and whose objects report a non-zero length. Getting this wrong is
  -- silent: a 40-op draw batch arrives as zero ops and reports success.
  local decoded = json.decode('{"id":"r1","ops":[{"kind":"pixels"},{"kind":"line"}],"n":3,"empty":[]}')
  local plain = A.toPlain(decoded)
  assertEq(type(plain), "table", "top level type")
  assertEq(plain.id, "r1", "scalar field")
  assertEq(type(plain.ops), "table", "array field type")
  assertEq(#plain.ops, 2, "array length")
  assertEq(plain.ops[1].kind, "pixels", "first element")
  assertEq(plain.ops[2].kind, "line", "second element")
  assertEq(plain.n, 3, "number field")
  assertEq(#plain.empty, 0, "empty array")
end)

check("a batch arriving as decoded JSON draws every op", function()
  -- End-to-end shape of the bug above: the command goes through handle_command
  -- exactly as it would from the wire.
  local raw = '{"id":"t","cmd":"draw.batch","args":{"paletteLock":false,"ops":[' ..
    '{"kind":"pixels","color":"#ff004d","points":[{"x":0,"y":0},{"x":1,"y":0}]},' ..
    '{"kind":"pixels","color":"#29adff","points":[{"x":0,"y":1}]}]}}'
  local reply = A.handleCommand(A.toPlain(json.decode(raw)))
  assert(reply.ok, "batch failed: " .. tostring(reply.error and reply.error.message))
  assertEq(reply.data.opsApplied, 2, "opsApplied")
  assertEq(reply.data.pixelsChanged, 3, "pixelsChanged")
end)

check("blob47 mask reduction yields exactly 47 canonical tiles", function()
  -- Computed, not hardcoded: if this ever stops being 47 the export refuses
  -- rather than writing a wangset that autotiles wrongly.
  local reply = A.handleCommand({ id = "t", cmd = "tileset.apply",
    args = { op = "list" } })
  assert(reply.ok, "tileset.list failed")
  assertEq(#A.blob47Masks(), 47, "canonical blob47 mask count")
  -- The all-empty and all-full masks must both be present.
  local masks = A.blob47Masks()
  assertEq(masks[1], 0, "first mask")
  assertEq(masks[#masks], 255, "last mask")
end)

check("tileset pack deduplicates a mockup and rebuilds it exactly", function()
  -- A 32x32 mockup of 8x8 cells: a 2x2 checker of two distinct tiles, so 16
  -- cells must collapse to 2 unique tiles.
  withMockSprite(32, 32, ColorMode.RGB, function()
  local painted = app.layer
  painted.name = "mockup"

  local drew = A.handleCommand({ id = "t", cmd = "draw.batch", args = {
    layer = "mockup", paletteLock = false,
    ops = (function()
      local ops = {}
      for row = 0, 3 do
        for col = 0, 3 do
          ops[#ops + 1] = {
            kind = "rect",
            rect = { x = col * 8, y = row * 8, width = 8, height = 8 },
            color = ((col + row) % 2 == 0) and "#ff004d" or "#29adff",
            fill  = ((col + row) % 2 == 0) and "#ff004d" or "#29adff",
          }
        end
      end
      return ops
    end)(),
  } })
  assert(drew.ok, "mockup draw failed: " .. tostring(drew.error and drew.error.message))

  local before = A.handleCommand({ id = "t", cmd = "pixels.read",
    args = { region = { x = 0, y = 0, width = 32, height = 32 } } })
  assert(before.ok, "read before failed")

  local packed = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "pack", layer = "mockup", name = "terrain", tileWidth = 8, tileHeight = 8,
  } })
  assert(packed.ok, "pack failed: " .. tostring(packed.error and packed.error.message))
  assertEq(packed.data.tileCount, 2, "unique tiles")
  assertEq(packed.data.cellCount, 16, "cells")
  assertEq(packed.data.reusedExact, 14, "exact reuse")
  assertEq(packed.data.columns, 4, "grid columns")

  -- The tilemap must reconstruct the mockup pixel for pixel, with the source
  -- layer hidden. That is the whole claim of `pack`.
  local after = A.handleCommand({ id = "t", cmd = "pixels.read",
    args = { region = { x = 0, y = 0, width = 32, height = 32 } } })
  assert(after.ok, "read after failed")
  for i = 1, #before.data.grid do
    local a = before.data.colors[before.data.grid[i] + 1]
    local b = after.data.colors[after.data.grid[i] + 1]
    if a ~= b then
      error("pixel " .. i .. " differs after packing: " .. tostring(a) .. " vs " .. tostring(b), 0)
    end
  end

  end)
end)

check("tileset pack refuses a canvas that is not a whole number of tiles", function()
  withMockSprite(30, 32, ColorMode.RGB, function()
  app.layer.name = "mockup"
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { layer = "mockup", paletteLock = false,
    ops = { { kind = "rect", rect = { x = 0, y = 0, width = 10, height = 10 },
              color = "#ffffff", fill = "#ffffff" } } } })
  local reply = A.handleCommand({ id = "t", cmd = "tileset.apply",
    args = { op = "pack", layer = "mockup", tileWidth = 16, tileHeight = 16 } })
  assert(not reply.ok, "packing a 30px canvas into 16px tiles should refuse")
  assertEq(reply.error.code, "invalid_args", "error code")
  assert(reply.error.message:find("whole number"), "message should explain why")
  end)
end)

check("tileset export writes a Tiled tileset, map and packed png", function()
  withMockSprite(32, 32, ColorMode.RGB, function()
  app.layer.name = "mockup"
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { layer = "mockup", paletteLock = false,
    ops = {
      { kind = "rect", rect = { x = 0, y = 0, width = 16, height = 16 }, color = "#ff004d", fill = "#ff004d" },
      { kind = "rect", rect = { x = 16, y = 16, width = 16, height = 16 }, color = "#29adff", fill = "#29adff" },
    } } })
  local packed = A.handleCommand({ id = "t", cmd = "tileset.apply",
    args = { op = "pack", layer = "mockup", name = "terrain", tileWidth = 16, tileHeight = 16 } })
  assert(packed.ok, "pack failed: " .. tostring(packed.error and packed.error.message))

  local out = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-terrain.tsj")
  local reply = A.handleCommand({ id = "t", cmd = "tileset.apply",
    args = { op = "export", layer = "terrain", path = out, format = "tiled" } })
  assert(reply.ok, "export failed: " .. tostring(reply.error and reply.error.message))

  local base = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-terrain")
  assert(app.fs.isFile(base .. ".png"), "packed png missing")
  assert(app.fs.isFile(base .. ".tsj"), "tileset json missing")
  assert(app.fs.isFile(base .. ".tmj"), "map json missing")

  local handle = io.open(base .. ".tsj", "r")
  local doc = json.decode(handle:read("a"))
  handle:close()
  assertEq(doc.type, "tileset", "tsj type")
  assertEq(doc.tilewidth, 16, "tile width")
  assertEq(doc.tilecount, reply.data.tileCount, "tile count")
  -- Aseprite's reserved empty tile must NOT occupy an atlas slot, or every
  -- real tile shifts by one and the map renders one tile off everywhere.
  assertEq(doc.tilecount, 2, "empty tile must be excluded from the atlas")
  assert(doc.image:find("%.png$"), "image reference should be the packed png")

  local mh = io.open(base .. ".tmj", "r")
  local map = json.decode(mh:read("a"))
  mh:close()
  assertEq(map.type, "map", "tmj type")
  assertEq(map.width, 2, "map width in tiles")
  assertEq(#map.layers[1].data, 4, "map data length")
  assertEq(map.tilesets[1].firstgid, 1, "firstgid")

  -- The mockup filled the top-left and bottom-right 16x16 cells and left the
  -- other two transparent, so the gids must be: tile, empty, empty, tile —
  -- with 0 meaning empty and every non-zero gid inside the tileset.
  local data = map.layers[1].data
  assertEq(data[2], 0, "transparent cell must be gid 0")
  assertEq(data[3], 0, "transparent cell must be gid 0")
  assert(data[1] > 0 and data[1] <= doc.tilecount, "gid " .. data[1] .. " out of range")
  assert(data[4] > 0 and data[4] <= doc.tilecount, "gid " .. data[4] .. " out of range")
  assert(data[1] ~= data[4], "two differently coloured cells must be different tiles")

  end)
end)

check("tileset export writes Godot and JSON targets", function()
  withMockSprite(32, 32, ColorMode.RGB, function()
  app.layer.name = "mockup"
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { layer = "mockup", paletteLock = false,
    ops = {
      { kind = "rect", rect = { x = 0, y = 0, width = 16, height = 16 }, color = "#ff004d", fill = "#ff004d" },
      { kind = "rect", rect = { x = 16, y = 0, width = 16, height = 16 }, color = "#29adff", fill = "#29adff" },
      { kind = "rect", rect = { x = 0, y = 16, width = 16, height = 16 }, color = "#00e436", fill = "#00e436" },
    } } })
  A.handleCommand({ id = "t", cmd = "tileset.apply",
    args = { op = "pack", layer = "mockup", name = "terrain", tileWidth = 16, tileHeight = 16 } })

  local base = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-godot")
  local godot = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "export", layer = "terrain", path = base .. ".tres", format = "godot" } })
  assert(godot.ok, "godot export failed: " .. tostring(godot.error and godot.error.message))
  assert(app.fs.isFile(base .. ".tres"), "tres missing")
  local gh = io.open(base .. ".tres", "r")
  local tres = gh:read("a")
  gh:close()
  assert(tres:find('%[gd_resource type="TileSet"'), "not a Godot TileSet resource")
  assert(tres:find('texture_region_size = Vector2i%(16, 16%)'), "missing region size")
  assert(tres:find('sources/0 = SubResource'), "atlas source not wired to the resource")
  -- Atlas coordinates start at 0:0; a stray entry for the dropped empty tile
  -- would push everything off by one slot.
  assert(tres:find('\n0:0/0 = 0'), "atlas must start at 0:0")

  local jbase = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-tiles")
  local jsonx = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "export", layer = "terrain", path = jbase .. ".json", format = "json" } })
  assert(jsonx.ok, "json export failed: " .. tostring(jsonx.error and jsonx.error.message))
  local jh = io.open(jbase .. ".json", "r")
  local doc = json.decode(jh:read("a"))
  jh:close()
  assertEq(doc.tileWidth, 16, "tile width")
  assertEq(doc.map.width, 2, "map width")
  assertEq(#doc.map.tiles, 4, "map tile count")
  assertEq(doc.tileCount, 3, "three painted cells, three tiles, empty excluded")
  assert(doc.indexing:find("atlas slot"), "the index convention must be stated in the file")

  local bad = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "export", layer = "terrain", path = jbase .. ".xyz", format = "nonsense" } })
  assert(not bad.ok, "an unknown format must be refused")
  assertEq(bad.error.code, "invalid_args", "error code")

  end)
end)

check("tileset stamp reports placements it could not make", function()
  withMockSprite(32, 32, ColorMode.RGB, function()
  app.layer.name = "mockup"
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { layer = "mockup", paletteLock = false,
    ops = { { kind = "rect", rect = { x = 0, y = 0, width = 16, height = 16 },
              color = "#ff004d", fill = "#ff004d" } } } })
  A.handleCommand({ id = "t", cmd = "tileset.apply",
    args = { op = "pack", layer = "mockup", name = "terrain", tileWidth = 16, tileHeight = 16 } })

  local reply = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "stamp", layer = "terrain",
    tiles = {
      { x = 0, y = 0, tile = 1 },   -- fine
      { x = 9, y = 9, tile = 1 },   -- outside the 2x2 grid
      { x = 1, y = 1, tile = 99 },  -- no such tile
    } } })
  assert(reply.ok, "stamp failed: " .. tostring(reply.error and reply.error.message))
  assertEq(reply.data.tileCount, 1, "placed")
  assertEq(reply.data.skipped, 2, "skipped")

  end)
end)

check("blob47 export writes a wangset whose ids are atlas slots", function()
  -- 48 tiles: the reserved empty one plus the 47 blob tiles. Built as a strip
  -- of 48 distinct 8px cells so packing yields exactly 47 unique tiles.
  withMockSprite(48 * 8, 8, ColorMode.RGB, function()
  app.layer.name = "mockup"
  local ops = {}
  for i = 0, 46 do
    -- Distinct colour per cell so no two cells dedupe into one tile.
    local c = string.format("#%02x%02x%02x", (i * 5) % 256, (i * 11) % 256, (i * 23) % 256)
    ops[#ops + 1] = { kind = "rect", rect = { x = i * 8, y = 0, width = 8, height = 8 },
                      color = c, fill = c }
  end
  local drew = A.handleCommand({ id = "t", cmd = "draw.batch",
    args = { layer = "mockup", paletteLock = false, ops = ops } })
  assert(drew.ok, "strip draw failed: " .. tostring(drew.error and drew.error.message))

  local packed = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "pack", layer = "mockup", name = "blob", tileWidth = 8, tileHeight = 8 } })
  assert(packed.ok, "pack failed: " .. tostring(packed.error and packed.error.message))
  assertEq(packed.data.tileCount, 47, "47 unique blob tiles")

  local base = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-blob47")
  local reply = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "export", layer = "blob", path = base .. ".tsj", format = "tiled", layout = "blob47" } })
  assert(reply.ok, "blob47 export failed: " .. tostring(reply.error and reply.error.message))

  local h = io.open(base .. ".tsj", "r")
  local doc = json.decode(h:read("a"))
  h:close()
  assertEq(#doc.wangsets, 1, "one wangset")
  local ws = doc.wangsets[1]
  assertEq(ws.name, "blob47", "wangset name")
  assertEq(#ws.wangtiles, 47, "wangtile count")
  assertEq(#ws.colors, 2, "terrain and empty must both be explicit")
  -- Ids are atlas slots, so they run 0..46 and every one must be in range.
  assertEq(ws.wangtiles[1].tileid, 0, "first wangtile id")
  assertEq(ws.wangtiles[47].tileid, 46, "last wangtile id")
  for _, wt in ipairs(ws.wangtiles) do
    assert(wt.tileid >= 0 and wt.tileid < doc.tilecount,
      "wangtile id " .. wt.tileid .. " outside the atlas (" .. doc.tilecount .. " tiles)")
    assertEq(#wt.wangid, 8, "wangid length")
    for _, v in ipairs(wt.wangid) do
      assert(v == 1 or v == 2, "wangid entries must name a colour, got " .. tostring(v))
    end
  end
  -- Mask 0 is all-empty and mask 255 is all-terrain; those bracket the set.
  assertEq(ws.wangtiles[1].wangid[1], 2, "first tile has no neighbours")
  assertEq(ws.wangtiles[47].wangid[1], 1, "last tile is fully surrounded")

  end)
end)

check("tileset export refuses blob47 without a full blob set", function()
  withMockSprite(32, 32, ColorMode.RGB, function()
  app.layer.name = "mockup"
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { layer = "mockup", paletteLock = false,
    ops = { { kind = "rect", rect = { x = 0, y = 0, width = 16, height = 16 },
              color = "#ff004d", fill = "#ff004d" } } } })
  A.handleCommand({ id = "t", cmd = "tileset.apply",
    args = { op = "pack", layer = "mockup", name = "terrain", tileWidth = 16, tileHeight = 16 } })
  local reply = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "export", layer = "terrain", format = "tiled", layout = "blob47",
    path = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-blob.tsj"),
  } })
  assert(not reply.ok, "a 1-tile set must not export as blob47")
  assert(reply.error.message:find("47"), "message should name the requirement")
  end)
end)

-- ── regressions from the 2026-09-08 multi-expert audit ──────────────────────

check("a closed polyline draws its closing edge", function()
  -- The outline loop stopped at #points - 1 while the fill loop wrapped, so a
  -- "closed" triangle shipped with one side missing and reported success.
  withMockSprite(16, 16, ColorMode.RGB, function()
  local ok = A.handleCommand({ id = "t", cmd = "draw.batch", args = { paletteLock = false, ops = {
    { kind = "polyline", closed = true, color = "#ff0000",
      points = { { x = 0, y = 0 }, { x = 10, y = 0 }, { x = 10, y = 10 } } } } } })
  assert(ok.ok, "draw failed: " .. tostring(ok.error and ok.error.message))
  local region = call("pixels.read", { region = { x = 0, y = 0, width = 16, height = 16 } })
  -- (5,5) sits on the closing diagonal (10,10) -> (0,0).
  local idx = region.grid[5 * 16 + 5 + 1]
  assert(idx ~= 0, "the closing edge is missing: (5,5) is transparent")
  assertEq(region.colors[idx + 1], "#ff0000", "colour on the closing edge")
  end)
end)

check("a thick line paints its whole brush into a tight cel", function()
  -- op_bounds ignored thickness, so the cel was grown to the endpoints only and
  -- Draw.pixel silently clipped the rest of the stamp.
  withMockSprite(32, 32, ColorMode.RGB, function()
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { paletteLock = false, ops = {
    { kind = "pixels", color = "#ffffff", points = { { x = 16, y = 16 } } } } } })
  local res = A.handleCommand({ id = "t", cmd = "draw.batch", args = { paletteLock = false, ops = {
    { kind = "line", color = "#ff0000", from = { x = 16, y = 16 }, to = { x = 16, y = 16 },
      thickness = 7 } } } })
  assert(res.ok, "draw failed: " .. tostring(res.error and res.error.message))
  assertEq(res.data.pixelsChanged, 49, "a 7x7 brush must land all 49 pixels")
  end)
end)

check("fuzzy tile packing refuses a non-RGB sprite", function()
  -- cell_distance reads RGB channels; on an indexed sprite those are palette
  -- indices, and comparing them merged two maximally different tiles into one.
  withMockSprite(32, 16, ColorMode.INDEXED, function()
  local reply = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "pack", tileWidth = 16, tileHeight = 16, tolerance = 50 } })
  assert(not reply.ok, "tolerance on an indexed sprite must be refused")
  assertEq(reply.error.code, "invalid_args", "error code")
  assert(reply.error.message:find("RGB"), "message should name the requirement")
  end)
end)

check("rotate by 0 reports that it changed nothing", function()
  -- `changed` was set after the branch chain, so a no-op claimed a full-canvas
  -- change and broke any agent using pixelsChanged to verify idempotency.
  withMockSprite(8, 8, ColorMode.RGB, function()
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { paletteLock = false, ops = {
    { kind = "pixels", color = "#00ff00", points = { { x = 1, y = 1 } } } } } })
  local zero = A.handleCommand({ id = "t", cmd = "transform.apply", args = { op = "rotate", angle = 0 } })
  assert(zero.ok, "rotate 0 failed: " .. tostring(zero.error and zero.error.message))
  assertEq(zero.data.pixelsChanged, 0, "a 0-degree rotation changes nothing")
  local ninety = A.handleCommand({ id = "t", cmd = "transform.apply", args = { op = "rotate", angle = 90 } })
  assert(ninety.ok, "rotate 90 failed: " .. tostring(ninety.error and ninety.error.message))
  assert(ninety.data.pixelsChanged > 0, "a 90-degree rotation does change something")
  end)
end)

check("validate actually runs its outline and banding checks", function()
  -- Both were advertised in the schema AND in the handler's own default set,
  -- but no branch read them: validate answered "Clean." without running either.
  withMockSprite(24, 24, ColorMode.RGB, function()
  -- A filled block with a deliberately broken outline: one edge pixel recoloured.
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { paletteLock = false, ops = {
    { kind = "rect", rect = { x = 4, y = 4, width = 16, height = 16 },
      color = "#000000", fill = "#ff004d" },
    { kind = "pixels", color = "#29adff", points = { { x = 10, y = 4 } } } } } })
  local report = call("validate.run", { checks = { "outline" } })
  local hit = false
  for _, f in ipairs(report.findings) do
    if f.check == "outline" then hit = true end
  end
  assert(hit, "expected an outline finding for a broken outline")

  local banding = call("validate.run", { checks = { "banding" } })
  local band = false
  for _, f in ipairs(banding.findings) do
    if f.check == "banding" then band = true end
  end
  assert(band, "expected a banding finding for a 16px straight colour boundary")
  end)
end)

check("cel list reports linked cels as linked", function()
  -- `linked = c.image ~= nil and false or false` collapsed to a constant false,
  -- so the tool always answered "nothing is linked".
  withMockSprite(8, 8, ColorMode.RGB, function()
  A.handleCommand({ id = "t", cmd = "draw.batch", args = { paletteLock = false, ops = {
    { kind = "pixels", color = "#ffffff", points = { { x = 0, y = 0 } } } } } })
  local before = call("cel.apply", { op = "list" })
  for _, c in ipairs(before.cels) do assertEq(c.linked, false, "a lone cel is not linked") end

  local dup = A.handleCommand({ id = "t", cmd = "frame.apply", args = { op = "duplicate", frame = 1, linkCels = true } })
  assert(dup.ok, "duplicate failed: " .. tostring(dup.error and dup.error.message))
  assertEq(dup.data.frameCount, 2, "frame added")
  local after = call("cel.apply", { op = "list" })
  local linked = 0
  for _, c in ipairs(after.cels) do if c.linked then linked = linked + 1 end end
  assert(linked >= 2, "expected the duplicated linked cels to report linked=true, got " .. linked)
  end)
end)

check("gradient honours dither and every declared direction", function()
  -- `dither` was declared in the schema and never read, and `diagonal`/`radial`
  -- both silently fell through to the vertical branch.
  withMockSprite(16, 16, ColorMode.RGB, function()
  local function grid(direction, dither)
    A.handleCommand({ id = "t", cmd = "draw.batch", args = { paletteLock = false, ops = {
      { kind = "clear" },
      { kind = "gradient", rect = { x = 0, y = 0, width = 16, height = 16 },
        from = "#000000", to = "#ffffff", steps = 4,
        direction = direction, dither = dither } } } })
    local r = call("pixels.read", { region = { x = 0, y = 0, width = 16, height = 16 } })
    local out = {}
    for i, idx in ipairs(r.grid) do out[i] = r.colors[idx + 1] end
    return out
  end

  local vertical = grid("vertical", false)
  local horizontal = grid("horizontal", false)
  local diagonal = grid("diagonal", false)
  local radial = grid("radial", false)

  local function differs(a, b)
    for i = 1, #a do if a[i] ~= b[i] then return true end end
    return false
  end
  assert(differs(vertical, horizontal), "horizontal must differ from vertical")
  assert(differs(vertical, diagonal), "diagonal must differ from vertical")
  assert(differs(vertical, radial), "radial must differ from vertical")

  local hard = grid("vertical", false)
  local dithered = grid("vertical", true)
  assert(differs(hard, dithered), "dither=true must change the result")
  -- A dithered band boundary mixes two colours within one row; a hard one does not.
  local function rowColours(cells, row)
    local seen = {}
    for x = 0, 15 do seen[cells[row * 16 + x + 1]] = true end
    local n = 0
    for _ in pairs(seen) do n = n + 1 end
    return n
  end
  local mixed = false
  for row = 0, 15 do if rowColours(dithered, row) > 1 then mixed = true end end
  assert(mixed, "a dithered vertical gradient must mix colours within a row")
  end)
end)

check("a new sprite reports an identifier that resolves", function()
  -- op=new answered "untitled", which find_sprite could not resolve, so feeding
  -- a tool's own returned identifier into the next call failed immediately.
  local made = call("sprite.manage", { op = "new", width = 8, height = 8, colorMode = "rgb" })
  assert(made.id, "op=new must report a stable id")
  local info = call("sprite.info", { sprite = "#" .. tostring(made.id), includePalette = false })
  assertEq(info.width, 8, "the reported id must resolve back to the same sprite")
  assertEq(info.id, made.id, "ids must round-trip")
  -- The display name must resolve too, when it is unambiguous.
  local byName = A.handleCommand({ id = "t", cmd = "sprite.info",
    args = { sprite = made.sprite, includePalette = false } })
  assert(byName.ok or byName.error.message:find("matches"),
    "a name lookup must either resolve or say the name is ambiguous, not 'no match'")
  call("sprite.manage", { op = "close", sprite = "#" .. tostring(made.id) })
  app.sprite = sprite
end)

check("selectionOnly refuses rather than widening to the whole cel", function()
  withMockSprite(16, 16, ColorMode.RGB, function()
  A.handleCommand({ id = "t", cmd = "select.apply", args = { op = "none" } })
  local reply = A.handleCommand({ id = "t", cmd = "draw.batch", args = {
    selectionOnly = true, paletteLock = false,
    ops = { { kind = "rect", rect = { x = 0, y = 0, width = 16, height = 16 },
              color = "#ff0000", fill = "#ff0000" } } } })
  assert(not reply.ok, "selectionOnly with no selection must refuse, not repaint everything")
  assertEq(reply.error.code, "invalid_args", "error code")
  end)
end)

-- Every op, not only 'pixels': before the clip moved into Draw.pixel, rect,
-- line, ellipse, fill, dither, gradient, replace, clear and blit all painted
-- straight through the selection while the schema promised otherwise.
check("selectionOnly clips every draw op to the selection", function()
  local base, ink = "#29adff", "#ff004d"
  local whole = { x = 0, y = 0, width = 16, height = 16 }
  local cases = {
    { kind = "rect", rect = whole, color = ink, fill = ink },
    { kind = "line", from = { x = 0, y = 8 }, to = { x = 15, y = 8 }, color = ink, thickness = 3 },
    { kind = "polyline", closed = true, color = ink, fill = ink,
      points = { { x = 0, y = 0 }, { x = 15, y = 0 }, { x = 15, y = 15 }, { x = 0, y = 15 } } },
    { kind = "ellipse", rect = whole, color = ink, fill = ink },
    { kind = "fill", at = { x = 2, y = 2 }, color = ink },
    { kind = "fill", at = { x = 2, y = 2 }, color = ink, contiguous = false },
    { kind = "replace", from = base, to = ink },
    { kind = "dither", rect = whole, colorA = ink, colorB = ink },
    { kind = "gradient", rect = whole, from = ink, to = ink },
    { kind = "clear" },
    { kind = "clear", region = whole },
    { kind = "blit", from = { x = 0, y = 0, width = 4, height = 4 }, to = { x = 6, y = 6 }, fromLayer = "src" },
  }
  for _, op in ipairs(cases) do
    withMockSprite(16, 16, ColorMode.RGB, function(mock)
      local target = mock.layers[1]
      local src = mock:newLayer()
      src.name = "src"
      call("draw.batch", { layer = "src", paletteLock = false,
        ops = { { kind = "rect", rect = whole, color = ink, fill = ink } } })
      call("draw.batch", { layer = target.name, paletteLock = false,
        ops = { { kind = "rect", rect = whole, color = base, fill = base } } })
      call("select.apply", { op = "rect", rect = { x = 0, y = 0, width = 8, height = 16 } })
      call("draw.batch", { layer = target.name, paletteLock = false, selectionOnly = true, ops = { op } })

      local cel = target:cel(1)
      local want = app.pixelColor.rgba(41, 173, 255, 255)
      local inside = 0
      for y = 0, 15 do
        for x = 0, 15 do
          local value = cel.image:getPixel(x - cel.position.x, y - cel.position.y)
          if x >= 8 and value ~= want then
            error(op.kind .. " wrote (" .. x .. "," .. y .. ") outside the selection", 0)
          end
          if x < 8 and value ~= want then inside = inside + 1 end
        end
      end
      assert(inside > 0, op.kind .. " changed nothing inside the selection")
    end)
  end
end)

check("a failed selectionOnly batch does not clip the next batch", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    call("select.apply", { op = "rect", rect = { x = 0, y = 0, width = 4, height = 4 } })
    local failed = A.handleCommand({ id = "t", cmd = "draw.batch", args = { selectionOnly = true,
      paletteLock = false, ops = { { kind = "pixels", points = { { x = 1, y = 1 } } } } } })
    assert(not failed.ok, "a pixel with no colour must fail")
    local drew = call("draw.batch", { paletteLock = false,
      ops = { { kind = "pixels", color = "#ff004d", points = { { x = 12, y = 12 } } } } })
    assertEq(drew.pixelsChanged, 1, "pixel outside the old selection")
  end)
end)

-- frame op 'reorder' called app.command.MoveFrame, which Aseprite 1.3 does not
-- have: every reorder failed with "command 'MoveFrame' not found".
check("frame reorder moves a frame's cels and duration, both directions, tags kept", function()
  withMockSprite(4, 1, ColorMode.RGB, function(mock)
    local layer = mock.layers[1]
    call("frame.apply", { op = "add", count = 2 })
    local colours = { "#ff004d", "#29adff", "#00e436" }
    for f = 1, 3 do
      call("draw.batch", { layer = layer.name, frame = f, paletteLock = false,
        ops = { { kind = "pixels", color = colours[f], points = { { x = f, y = 0 } } } } })
      mock.frames[f].duration = f / 10
    end
    mock:newTag(1, 3).name = "cycle"
    local function order()
      local out = {}
      for f = 1, 3 do
        local cel = layer:cel(f)
        local x = -1
        if cel then
          for px in cel.image:pixels() do
            if app.pixelColor.rgbaA(px()) > 0 then x = px.x + cel.position.x end
          end
        end
        out[#out + 1] = x .. "@" .. math.floor(mock.frames[f].duration * 10 + 0.5)
      end
      return table.concat(out, " ")
    end
    call("frame.apply", { op = "reorder", frame = 1, toIndex = 3 })
    assertEq(order(), "2@2 3@3 1@1", "frame 1 moved to the end")
    call("frame.apply", { op = "reorder", frame = 3, toIndex = 1 })
    assertEq(order(), "1@1 2@2 3@3", "and back to the front")
    assertEq(mock.tags[1].fromFrame.frameNumber .. "-" .. mock.tags[1].toFrame.frameNumber, "1-3", "tag range")
    -- A tag covering only the moved frame would die with the deleted original.
    local hit = mock:newTag(2, 2)
    hit.name = "hit"
    call("frame.apply", { op = "reorder", frame = 2, toIndex = 3 })
    local names = {}
    for _, t in ipairs(mock.tags) do names[#names + 1] = t.name .. ":" .. t.fromFrame.frameNumber .. "-" .. t.toFrame.frameNumber end
    table.sort(names)
    assertEq(table.concat(names, " "), "cycle:1-3 hit:2-2", "one-frame tag survives")
  end)
end)

-- `tolerance` was declared on op 'fill' and never read: every fill was exact.
check("fill tolerance spreads across near colours and stops at far ones", function()
  for _, case in ipairs({ { tolerance = 0, want = 1 }, { tolerance = 8, want = 3 } }) do
    withMockSprite(4, 1, ColorMode.RGB, function()
      call("draw.batch", { paletteLock = false, ops = {
        { kind = "pixels", color = "#808080", points = { { x = 0, y = 0 } } },
        { kind = "pixels", color = "#848484", points = { { x = 1, y = 0 } } },
        { kind = "pixels", color = "#7c7c7c", points = { { x = 2, y = 0 } } },
        { kind = "pixels", color = "#ff0000", points = { { x = 3, y = 0 } } } } })
      local r = call("draw.batch", { paletteLock = false,
        ops = { { kind = "fill", at = { x = 0, y = 0 }, color = "#000000", tolerance = case.tolerance } } })
      assertEq(r.pixelsChanged, case.want, "pixels filled at tolerance " .. case.tolerance)
    end)
  end
end)

check("stamping onto a brand-new tilemap layer creates a TILEMAP cel", function()
  -- The known-bug regression test only ever stamped onto a layer that `pack`
  -- had already given a cel, so it never took the branch that was the fix.
  withMockSprite(32, 32, ColorMode.RGB, function(t)
  local made = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "create_layer", name = "terrain", tileWidth = 16, tileHeight = 16 } })
  assert(made.ok, "create_layer failed: " .. tostring(made.error and made.error.message))

  local layer = nil
  for _, l in ipairs(t.layers) do if l.name == "terrain" then layer = l end end
  assert(layer, "tilemap layer not found")
  assert(layer:cel(1) == nil, "precondition: the new tilemap layer has no cel yet")

  -- Give the tileset one real tile to stamp.
  local ts = layer.tileset
  local tile = t:newTile(ts)
  local img = Image(16, 16, ColorMode.RGB)
  img:clear(app.pixelColor.rgba(255, 0, 77, 255))
  tile.image = img

  local stamped = A.handleCommand({ id = "t", cmd = "tileset.apply", args = {
    op = "stamp", layer = "terrain", tiles = { { x = 0, y = 0, tile = tile.index } } } })
  assert(stamped.ok, "stamp failed: " .. tostring(stamped.error and stamped.error.message))
  assertEq(stamped.data.tileCount, 1, "one tile placed")

  local cel = layer:cel(1)
  assert(cel, "stamp must have created a cel")
  assertEq(tostring(cel.image.colorMode), tostring(ColorMode.TILEMAP), "cel must be a TILEMAP image")
  assertEq(app.pixelColor.tileI(cel.image:getPixel(0, 0)), tile.index, "the stamped tile index")
  end)
end)

check("export op frames writes one file per frame", function()
  -- The only export op with no coverage at any level. The implementation is a
  -- single saveCopyAs and relies on Aseprite expanding {frame} itself, which is
  -- true but was entirely unverified.
  withMockSprite(8, 8, ColorMode.RGB, function(s)
    A.handleCommand({ id = "t", cmd = "draw.batch", args = { paletteLock = false,
      ops = { { kind = "pixels", color = "#ff0000", points = { { x = 0, y = 0 } } } } } })
    A.handleCommand({ id = "t", cmd = "frame.apply", args = { op = "add", count = 2 } })

    local dir = app.fs.joinPath(app.fs.tempPath, "ai-artist-frames-test")
    app.fs.makeAllDirectories(dir)
    for _, existing in ipairs(app.fs.listFiles(dir)) do
      os.remove(app.fs.joinPath(dir, existing))
    end

    local reply = A.handleCommand({ id = "t", cmd = "export.run", args = {
      op = "frames", path = app.fs.joinPath(dir, "walk_{frame}.png") } })
    assert(reply.ok, "frames export failed: " .. tostring(reply.error and reply.error.message))

    local written = 0
    for _ in ipairs(app.fs.listFiles(dir)) do written = written + 1 end
    assertEq(written, 3, "one PNG per frame")
  end)
end)

check("Lua CIELAB agrees with the TypeScript port, number for number", function()
  -- These are the same fixtures tests/color.test.ts pins. ADR-0001 accepts the
  -- duplication only on the condition that both are held to one expectation;
  -- before this check that condition was documented but not enforced.
  local function lab(hex)
    local l, a, b = A.rgbToLab(A.hexToColor(hex).red, A.hexToColor(hex).green, A.hexToColor(hex).blue)
    return l, a, b
  end
  local white = select(1, lab("#ffffff"))
  local black = select(1, lab("#000000"))
  assert(math.abs(white - 100) < 0.5, "white L* should be 100, got " .. white)
  assert(math.abs(black) < 0.5, "black L* should be 0, got " .. black)

  local function de(h1, h2)
    local c1, c2 = A.hexToColor(h1), A.hexToColor(h2)
    return A.deltaE(c1.red, c1.green, c1.blue, c2.red, c2.green, c2.blue)
  end
  assertEq(de("#ff0000", "#ff0000"), 0, "identical colours")
  assert(de("#ff0000", "#fe0101") < 2, "near-identical reds should be under 2")
  assert(de("#ff0000", "#0000ff") > 100, "red vs blue should exceed 100")

  -- The case that motivates CIELAB over RGB: a mid grey must snap to grey, not
  -- to saturated green, which naive RGB distance would pick.
  -- Capture BEFORE creating: Sprite() makes itself active, so capturing after
  -- would restore the scratch document we are about to close.
  local previous = app.sprite
  local pal = Sprite(1, 1, ColorMode.RGB)
  pal.palettes[1]:resize(4)
  pal.palettes[1]:setColor(0, Color{ r = 0, g = 0, b = 0 })
  pal.palettes[1]:setColor(1, Color{ r = 128, g = 128, b = 128 })
  pal.palettes[1]:setColor(2, Color{ r = 0, g = 255, b = 0 })
  pal.palettes[1]:setColor(3, Color{ r = 255, g = 255, b = 255 })
  local snapped, distance = A.snapColorToPalette(pal, Color{ r = 122, g = 122, b = 122 })
  assertEq(A.colorToHex(snapped, false), "#808080", "mid grey must snap to grey")
  assert(distance < 5, "snap distance should be small, got " .. tostring(distance))
  pal:close()
  if previous then app.sprite = previous end

  -- Shading must cool the shadow, not merely darken it — the same property
  -- tests/color.test.ts asserts for hueShiftShade.
  local base = A.hexToColor("#c04030")
  local shadow = A.shadeColor(base, -0.4)
  local light = A.shadeColor(base, 0.4)
  assert(select(1, A.rgbToLab(shadow.red, shadow.green, shadow.blue))
       < select(1, A.rgbToLab(base.red, base.green, base.blue)), "shadow must be darker")
  assert(select(1, A.rgbToLab(light.red, light.green, light.blue))
       > select(1, A.rgbToLab(base.red, base.green, base.blue)), "highlight must be lighter")
  assert((base.red - shadow.red) > (base.blue - shadow.blue),
    "red must fall faster than blue when shading down (the hue shift)")
end)

check("json encoder emits arrays for empty tables", function()
  assertEq(A.encodeJson({}), "[]", "empty table")
  assertEq(A.encodeJson({ 1, 2 }), "[1,2]", "array")
  assertEq(A.encodeJson({ a = 1 }), '{"a":1}', "object")
  assertEq(A.encodeJson("a\"b"), '"a\\"b"', "escaped string")
end)

check("look.preview writes an upscaled png", function()
  local out = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-preview.png")
  local meta = call("look.preview", { path = out, frame = 1 })
  assertEq(meta.sourceWidth, 16, "source width")
  assert(meta.scale > 1, "expected an upscale for a 16px sprite")
  assert(app.fs.isFile(out), "preview file was not written")
  assertEq(meta.width, 16 * meta.scale, "output width")
end)

check("look.filmstrip composites every frame", function()
  local out = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-strip.png")
  local meta = call("look.filmstrip", { path = out })
  assertEq(meta.frames, 4, "frame count")
  assert(app.fs.isFile(out), "filmstrip file was not written")
end)

--------------------------------------------------------------------------------
-- Palette commands
--
-- Nothing below was covered before: the palette handlers are the ones an agent
-- reaches for first on a style-matching task, and a wrong palette silently
-- ruins every pixel drawn afterwards.
--------------------------------------------------------------------------------

check("palette.get reports the sprite's colours", function()
  local pal = call("palette.get")
  assertEq(pal.size, 4, "palette size")
  assertEq(pal.colors[2], "#ff004d", "second entry")
end)

check("palette.set replaces the whole palette", function()
  withMockSprite(8, 8, ColorMode.RGB, function()
    call("palette.set", { colors = { "#000000", "#ffffff" }, replace = true })
    local pal = call("palette.get")
    assertEq(pal.size, 2, "size after replace")
    assertEq(pal.colors[1], "#000000", "first entry")
    assertEq(pal.colors[2], "#ffffff", "second entry")
  end)
end)

check("palette.set append leaves earlier entries alone", function()
  withMockSprite(8, 8, ColorMode.RGB, function()
    call("palette.set", { colors = { "#111111", "#222222" }, replace = true })
    call("palette.set", { colors = { "#333333" }, append = true })
    local pal = call("palette.get")
    assertEq(pal.size, 3, "size after append")
    assertEq(pal.colors[1], "#111111", "first entry survived")
    assertEq(pal.colors[3], "#333333", "appended entry")
  end)
end)

check("palette.stats counts usage and names off-palette colours", function()
  withMockSprite(8, 8, ColorMode.RGB, function()
    call("palette.set", { colors = { "#ff004d" }, replace = true })
    call("draw.batch", {
      paletteLock = false,
      ops = {
        { kind = "rect", rect = { x = 0, y = 0, width = 4, height = 4 }, fill = "#ff004d" },
        { kind = "rect", rect = { x = 5, y = 5, width = 2, height = 2 }, fill = "#00ff00" },
      },
    })
    local stats = call("palette.stats")

    local used = nil
    for _, entry in ipairs(stats.usage) do
      if entry.hex:sub(1, 7) == "#ff004d" then used = entry.pixels end
    end
    assert(used ~= nil and used > 0, "palette colour reported as unused")

    local found_off = false
    for _, entry in ipairs(stats.offPalette or {}) do
      if entry.hex:sub(1, 7) == "#00ff00" then found_off = true end
    end
    assert(found_off, "off-palette colour was not reported")
  end)
end)

check("palette.load reads a palette file from disk", function()
  local path = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-palette.gpl")
  local handle = assert(io.open(path, "w"), "could not write the test palette")
  handle:write("GIMP Palette\nName: ai-artist-test\n#\n0 0 0\t black\n255 0 77\t red\n")
  handle:close()

  withMockSprite(8, 8, ColorMode.RGB, function()
    local loaded = call("palette.load", { path = path })
    assert(loaded.size >= 2, "expected at least the two colours in the file")
    assertEq(loaded.colors[2], "#ff004d", "second colour from the file")
  end)
  os.remove(path)
end)

--------------------------------------------------------------------------------
-- Reference images
--------------------------------------------------------------------------------

check("reference.apply imports, lists, samples and removes", function()
  -- A real file on disk, because that is the only input this command takes.
  local ref_path = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-reference.png")
  withMockSprite(6, 6, ColorMode.RGB, function()
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 0, y = 0, width = 6, height = 6 }, fill = "#29adff" } },
    })
    call("export.run", { op = "png", path = ref_path })
  end)
  assert(app.fs.isFile(ref_path), "the reference fixture was not written")

  withMockSprite(6, 6, ColorMode.RGB, function(mock)
    assertEq(#call("reference.apply", { op = "list" }).references, 0, "reference count before import")

    call("reference.apply", { op = "import", path = ref_path })
    -- Regression: app.open made the reference active and closing it left NO
    -- active sprite, which broke every transaction that followed and switched
    -- the user's tab out from under them.
    assert(app.sprite == mock, "importing a reference stole the active sprite")
    local listed = call("reference.apply", { op = "list" }).references
    assertEq(#listed, 1, "reference count after import")

    local sampled = call("reference.apply", { op = "sample_palette", path = ref_path })
    assert(sampled.palette and #sampled.palette > 0, "sampling returned no colours")
    assert(sampled.palette[1].hex:match("^#%x%x%x%x%x%x$"), "sampled colour is not a hex string")

    call("reference.apply", { op = "remove", name = listed[1] })
    assertEq(#call("reference.apply", { op = "list" }).references, 0, "reference survived removal")
  end)
  os.remove(ref_path)
end)

check("reference.apply leaves the user's site alone when reading the file throws", function()
  local ref_path = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-reference-throw.png")
  withMockSprite(6, 6, ColorMode.RGB, function(mock)
    mock:saveCopyAs(ref_path)
  end)

  withMockSprite(6, 6, ColorMode.RGB, function(mock)
    mock:newEmptyFrame()
    mock:newLayer()
    app.frame = mock.frames[2]
    app.layer = mock.layers[1]
    local open_before = #app.sprites

    -- Fail after app.open, inside the read: the path the scorer found uncaged.
    local real_image = Image
    Image = function(...)
      local img = real_image(...)
      return setmetatable({}, { __index = function(_, k)
        if k == "drawSprite" then return function() error("simulated read failure", 0) end end
        local v = img[k]
        if type(v) == "function" then return function(_, ...) return v(img, ...) end end
        return v
      end })
    end
    local ok, reply = pcall(A.handleCommand, { id = "t", cmd = "reference.apply",
      args = { op = "sample_palette", path = ref_path } })
    Image = real_image

    assert(ok, "handler raised instead of replying: " .. tostring(reply))
    assertEq(reply.ok, false, "a failed read must be reported")
    assertEq(#app.sprites, open_before, "the reference file was left open")
    assert(app.sprite == mock, "a failed read left the reference as the active sprite")
    assertEq(app.frame.frameNumber, 2, "active frame changed")
    assert(app.layer == mock.layers[1], "active layer changed")
  end)
  os.remove(ref_path)
end)

--- A 12x4 strip of three 4x4 panels — red, blue, white — written to disk, the
--- shape a storyboard sheet from an image model arrives in.
local function write_strip(path)
  withMockSprite(12, 4, ColorMode.RGB, function()
    call("draw.batch", {
      paletteLock = false,
      ops = {
        { kind = "rect", rect = { x = 0, y = 0, width = 4, height = 4 }, fill = "#ff004d" },
        { kind = "rect", rect = { x = 4, y = 0, width = 4, height = 4 }, fill = "#29adff" },
        { kind = "rect", rect = { x = 8, y = 0, width = 4, height = 4 }, fill = "#fff1e8" },
      },
    })
    call("export.run", { op = "png", path = path })
  end)
end

local function red_of(px) return app.pixelColor.rgbaR(px) end
local function blue_of(px) return app.pixelColor.rgbaB(px) end

check("reference.apply grid puts storyboard panel i on frame i", function()
  local strip = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-strip.png")
  write_strip(strip)

  withMockSprite(4, 4, ColorMode.RGB, function(mock)
    mock:newEmptyFrame()
    -- Two frames for three panels: refused, and nothing is imported.
    local reply = A.handleCommand({ id = "t", cmd = "reference.apply",
      args = { op = "import", path = strip, grid = { columns = 3, rows = 1 } } })
    assertEq(reply.ok, false, "too few frames must be refused")
    assertEq(reply.error.code, "invalid_args", "error code")
    assertEq(#mock.layers, 1, "a refused import left a layer behind")

    mock:newEmptyFrame()
    local result = call("reference.apply", { op = "import", path = strip, grid = { columns = 3, rows = 1 } })
    assertEq(result.panels, 3, "panels")
    assertEq(#result.frames, 3, "frames reported")
    local layer = mock.layers[#mock.layers]
    assertEq(layer.name, "reference", "layer name")
    local expected = { { 255, 77 }, { 41, 255 }, { 255, 232 } }
    for n = 1, 3 do
      local px = layer:cel(n).image:getPixel(0, 0)
      assertEq(red_of(px), expected[n][1], "frame " .. n .. " red")
      assertEq(blue_of(px), expected[n][2], "frame " .. n .. " blue")
    end
  end)

  withMockSprite(4, 4, ColorMode.RGB, function(mock)
    call("reference.apply", { op = "import", path = strip, region = { x = 4, y = 0, width = 4, height = 4 } })
    local px = mock.layers[#mock.layers]:cel(1).image:getPixel(0, 0)
    assertEq(blue_of(px), 255, "region should import the blue panel")
    local sampled = call("reference.apply", { op = "sample_palette", path = strip,
      region = { x = 8, y = 0, width = 4, height = 4 } })
    assertEq(#sampled.palette, 1, "a one-panel region samples one colour")
    assertEq(sampled.palette[1].hex, "#fff1e8", "sampled colour")
  end)
  os.remove(strip)
end)

check("look.compare shows the reference beside the art and changes nothing", function()
  local strip = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-strip.png")
  local out = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-compare.png")
  write_strip(strip)

  withMockSprite(4, 4, ColorMode.RGB, function(mock)
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 0, y = 0, width = 4, height = 4 }, fill = "#ff004d" } },
    })
    call("reference.apply", { op = "import", path = strip, region = { x = 4, y = 0, width = 4, height = 4 } })
    local ref = mock.layers[#mock.layers]
    local modified = mock.isModified

    local meta = call("look.compare", { path = out, scale = 1 })
    assertEq(meta.width, 9, "two 4px halves and a 1px gap")
    assertEq(meta.reference, "reference", "reference layer")

    local shot = app.open(out)
    app.sprite = mock
    local img = Image(shot.width, shot.height, ColorMode.RGB)
    img:drawSprite(shot, shot.frames[1])
    shot:close()
    app.sprite = mock
    -- Left: the reference at full opacity, not blended with the art under it.
    assertEq(blue_of(img:getPixel(0, 0)), 255, "left half is the reference")
    assertEq(red_of(img:getPixel(0, 0)), 41, "left half is not blended with the art")
    -- Right: the art alone, with the half-transparent reference taken out.
    assertEq(red_of(img:getPixel(5, 0)), 255, "right half is the art")
    assertEq(blue_of(img:getPixel(5, 0)), 77, "right half has no reference over it")

    assertEq(#mock.layers, 2, "compare must not add or remove layers")
    assertEq(ref.opacity, 128, "compare must not change the reference opacity")
    assertEq(ref.isVisible, true, "compare must not hide the reference")
    assertEq(mock.isModified, modified, "compare must not mark the document modified")
  end)
  os.remove(strip)
  os.remove(out)
end)

--------------------------------------------------------------------------------
-- Transform ops that had no coverage
--------------------------------------------------------------------------------

check("transform crop_to_content shrinks the canvas to the art", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 4, y = 4, width = 4, height = 4 }, fill = "#ff004d" } },
    })
    call("transform.apply", { op = "crop_to_content" })
    assert(mock.width < 16 or mock.height < 16, "canvas was not cropped")
  end)
end)

check("transform translate moves the art", function()
  withMockSprite(16, 16, ColorMode.RGB, function()
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 0, y = 0, width = 2, height = 2 }, fill = "#ff004d" } },
    })
    call("transform.apply", { op = "translate", dx = 4, dy = 4 })
    local region = call("pixels.read", { region = { x = 0, y = 0, width = 16, height = 16 } })
    local moved = region.grid[4 * 16 + 4 + 1]
    assert(moved ~= 0, "nothing at the destination after translate")
  end)
end)

check("transform scale enlarges the cel image, leaving the canvas alone", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 0, y = 0, width = 4, height = 4 }, fill = "#ff004d" } },
    })
    local before = mock.cels[1].image.width
    call("transform.apply", { op = "scale", factor = 2 })
    assertEq(mock.cels[1].image.width, before * 2, "cel image width after 2x scale")
    assertEq(mock.width, 16, "canvas must not change")
  end)
end)

check("transform outline draws a border around the art", function()
  withMockSprite(16, 16, ColorMode.RGB, function()
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 5, y = 5, width = 4, height = 4 }, fill = "#ff004d" } },
    })
    local before = call("pixels.read", { region = { x = 0, y = 0, width = 16, height = 16 } })
    local before_set = 0
    for _, v in ipairs(before.grid) do if v ~= 0 then before_set = before_set + 1 end end

    call("transform.apply", { op = "outline", color = "#000000" })

    local after = call("pixels.read", { region = { x = 0, y = 0, width = 16, height = 16 } })
    local after_set = 0
    for _, v in ipairs(after.grid) do if v ~= 0 then after_set = after_set + 1 end end
    assert(after_set > before_set, "outline added no pixels")
  end)
end)

--------------------------------------------------------------------------------
-- Selection ops that had no coverage
--------------------------------------------------------------------------------

check("select all covers the canvas and invert empties it", function()
  withMockSprite(10, 10, ColorMode.RGB, function(mock)
    call("select.apply", { op = "all" })
    assertEq(mock.selection.bounds.width, 10, "width selected by 'all'")

    call("select.apply", { op = "invert" })
    assert(mock.selection.isEmpty or mock.selection.bounds.width == 0,
      "inverting a full selection should leave nothing")
  end)
end)

check("select ellipse stays inside its bounding box", function()
  withMockSprite(12, 12, ColorMode.RGB, function(mock)
    call("select.apply", { op = "ellipse", rect = { x = 2, y = 2, width = 8, height = 8 } })
    local b = mock.selection.bounds
    assert(not mock.selection.isEmpty, "ellipse selected nothing")
    assert(b.x >= 2 and b.y >= 2 and b.width <= 8 and b.height <= 8,
      "ellipse escaped its bounding box")
    -- A corner of the box must be outside an inscribed ellipse.
    assert(not mock.selection:contains(2, 2), "corner of the box was selected")
  end)
end)

check("select color picks up exactly the painted pixels", function()
  withMockSprite(10, 10, ColorMode.RGB, function(mock)
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 3, y = 3, width = 4, height = 4 }, fill = "#ff004d" } },
    })
    call("select.apply", { op = "color", color = "#ff004d" })
    assert(not mock.selection.isEmpty, "colour selection was empty")
    assert(mock.selection:contains(4, 4), "a painted pixel was not selected")
    assert(not mock.selection:contains(0, 0), "an unpainted pixel was selected")
  end)
end)

check("select grow and shrink change the selected area", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    call("select.apply", { op = "rect", rect = { x = 6, y = 6, width = 4, height = 4 } })
    local base = mock.selection.bounds.width

    call("select.apply", { op = "grow", pixels = 2 })
    local grown = mock.selection.bounds.width
    assert(grown > base, "grow did not expand the selection (" .. base .. " -> " .. grown .. ")")

    call("select.apply", { op = "shrink", pixels = 2 })
    local shrunk = mock.selection.bounds.width
    assert(shrunk < grown, "shrink did not contract the selection")
  end)
end)

--------------------------------------------------------------------------------
-- Sprite management ops that had no coverage
--------------------------------------------------------------------------------

check("opening a numbered file loads that file alone, not its siblings as frames", function()
  local previous = app.sprite
  local dir = app.fs.joinPath(app.fs.tempPath, "ai-artist-open-" .. os.time())
  app.fs.makeAllDirectories(dir)
  local written, opened = {}, {}
  local function path(name)
    local full = app.fs.joinPath(dir, name)
    written[#written + 1] = full
    return full
  end

  local ok, err = pcall(function()
    for i = 1, 3 do
      local still = Sprite(4, 4, ColorMode.RGB)
      still:saveCopyAs(path(i .. ".png"))
      still:close()
    end
    -- Two of them, so the animated file has a numbered sibling too.
    for i = 1, 2 do
      local animated = Sprite(4, 4, ColorMode.RGB)
      animated:newEmptyFrame()
      animated:newEmptyFrame()
      animated:saveCopyAs(path("walk" .. i .. ".aseprite"))
      animated:close()
    end

    call("sprite.manage", { op = "open", path = app.fs.joinPath(dir, "1.png") })
    opened[#opened + 1] = app.sprite
    assertEq(app.fs.fileName(app.sprite.filename), "1.png", "opened file")
    assertEq(#app.sprite.frames, 1, "frames of a numbered still")

    call("sprite.manage", { op = "open", path = app.fs.joinPath(dir, "walk1.aseprite") })
    opened[#opened + 1] = app.sprite
    assertEq(#app.sprite.frames, 3, "frames of an animated file")

    local missing = A.handleCommand({ id = "t", cmd = "sprite.manage",
      args = { op = "open", path = app.fs.joinPath(dir, "nope.png") } })
    assert(not missing.ok, "opening a missing file reported success")
  end)

  for _, s in ipairs(opened) do pcall(function() s:close() end) end
  for _, file in ipairs(written) do os.remove(file) end
  app.fs.removeDirectory(dir)
  if previous then pcall(function() app.sprite = previous end) end
  if not ok then error(err, 0) end
end)

check("sprite.manage resize_canvas changes the canvas, not the art", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    call("sprite.manage", { op = "resize_canvas", width = 16, height = 12 })
    assertEq(mock.width, 16, "width after resize_canvas")
    assertEq(mock.height, 12, "height after resize_canvas")
  end)
end)

check("sprite.manage set_properties changes colour mode and pixel ratio", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    call("sprite.manage", { op = "set_properties", pixelAspect = "2:1" })
    assertEq(mock.pixelRatio.width, 2, "pixel ratio width")

    call("sprite.manage", { op = "set_properties", colorMode = "indexed" })
    assert(mock.colorMode == ColorMode.INDEXED, "colour mode was not changed")
  end)
end)

--------------------------------------------------------------------------------
-- Export formats that had no coverage
--------------------------------------------------------------------------------

check("export writes png, gif and a spritesheet with its atlas", function()
  local base = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-export")
  local png, gif, sheet = base .. ".png", base .. ".gif", base .. "-sheet.png"
  local atlas = base .. "-sheet.json"

  withMockSprite(8, 8, ColorMode.RGB, function()
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 1, y = 1, width = 4, height = 4 }, fill = "#ff004d" } },
    })
    call("frame.apply", { op = "add", count = 2 })

    call("export.run", { op = "png", path = png })
    assert(app.fs.isFile(png), "png was not written")

    call("export.run", { op = "gif", path = gif })
    assert(app.fs.isFile(gif), "gif was not written")

    local sheeted = call("export.run", { op = "spritesheet", path = sheet })
    assert(app.fs.isFile(sheet), "spritesheet image was not written")
    assert(sheeted.atlas ~= nil, "spritesheet reported no atlas file")
    assert(app.fs.isFile(atlas), "spritesheet json was not written next to it")
  end)

  for _, f in ipairs({ png, gif, sheet, atlas }) do os.remove(f) end
end)

check("spritesheet and frames honour scale, and leave the source sprite alone", function()
  -- Regression: both ops accepted `scale` and ignored it — the schema promised
  -- an upscale, the call succeeded, and the file came out at 1×.
  local base = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-scale")
  local sheet, atlas = base .. "-sheet.png", base .. "-sheet.json"
  local dir = base .. "-frames"
  app.fs.makeAllDirectories(dir)
  for _, existing in ipairs(app.fs.listFiles(dir)) do os.remove(app.fs.joinPath(dir, existing)) end

  withMockSprite(8, 6, ColorMode.RGB, function(s)
    call("draw.batch", { paletteLock = false,
      ops = { { kind = "pixels", color = "#ff004d", points = { { x = 0, y = 0 } } } } })
    call("frame.apply", { op = "add", count = 2 })
    local open_before = #app.sprites

    call("export.run", { op = "spritesheet", path = sheet, scale = 4, sheetType = "horizontal" })
    local img = Image{ fromFile = sheet }
    assertEq(img.width, 8 * 4 * 3, "sheet width is three frames at 4×")
    assertEq(img.height, 6 * 4, "sheet height is one frame at 4×")
    local frames = json.decode(io.open(atlas):read("a")).frames
    assertEq(frames[1].frame.w, 8 * 4, "the atlas describes the scaled texture")

    call("export.run", { op = "frames", path = app.fs.joinPath(dir, "f_{frame}.png"), scale = 3 })
    local first = Image{ fromFile = app.fs.joinPath(dir, "f_0.png") }
    assertEq(first.width, 8 * 3, "each frame file is 3×")

    assertEq(s.width, 8, "the source sprite was not resized")
    assertEq(#app.sprites, open_before, "the scratch copy was closed")
  end)

  for _, f in ipairs({ sheet, atlas }) do os.remove(f) end
  for _, existing in ipairs(app.fs.listFiles(dir)) do os.remove(app.fs.joinPath(dir, existing)) end
end)

-- `layers` and `tags` were declared on export and never read: every export
-- wrote every layer and every frame, and reported success.
check("export honours layers and tags on png, gif, frames and spritesheet", function()
  local base = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-filter")
  local dir = base .. "-frames"
  app.fs.makeAllDirectories(dir)
  for _, existing in ipairs(app.fs.listFiles(dir)) do os.remove(app.fs.joinPath(dir, existing)) end

  withMockSprite(4, 1, ColorMode.RGB, function(s)
    s.layers[1].name = "back"
    s:newLayer().name = "front"
    call("frame.apply", { op = "add", count = 3 })
    for f = 1, 4 do
      call("draw.batch", { layer = "back", frame = f, paletteLock = false,
        ops = { { kind = "pixels", color = "#29adff", points = { { x = 0, y = 0 } } } } })
      call("draw.batch", { layer = "front", frame = f, paletteLock = false,
        ops = { { kind = "pixels", color = "#ff004d", points = { { x = 3, y = 0 } } } } })
    end
    s:newTag(1, 2).name = "idle"
    s:newTag(3, 4).name = "walk"
    local open_before = #app.sprites
    local function alpha(img, x) return app.pixelColor.rgbaA(img:getPixel(x, 0)) end

    call("export.run", { op = "png", path = base .. ".png", layers = { "front" } })
    local png = Image{ fromFile = base .. ".png" }
    assertEq(alpha(png, 0) .. "," .. alpha(png, 3), "0,255", "png: back left out, front kept")

    call("export.run", { op = "gif", path = base .. ".gif", tags = { "walk" } })
    assertEq(#Sprite{ fromFile = base .. ".gif" }.frames, 2, "gif: only the walk frames")
    app.sprite:close()
    app.sprite = s

    call("export.run", { op = "frames", path = app.fs.joinPath(dir, "f_{frame}.png"), tags = { "idle" }, layers = { "back" } })
    local written = app.fs.listFiles(dir)
    assertEq(#written, 2, "frames: two idle frames written")
    local f0 = Image{ fromFile = app.fs.joinPath(dir, "f_0.png") }
    assertEq(alpha(f0, 0) .. "," .. alpha(f0, 3), "255,0", "frames: front left out")

    call("export.run", { op = "spritesheet", path = base .. "-sheet.png", tags = { "walk" }, includeJson = false })
    assertEq(Image{ fromFile = base .. "-sheet.png" }.width, 8, "spritesheet: two frames wide")

    local bad = A.handleCommand({ id = "t", cmd = "export.run", args = { op = "gif", path = base .. ".gif", tags = { "run" } } })
    assert(not bad.ok and bad.error.code == "invalid_args", "an unknown tag is refused, not exported as everything")
    local whole = A.handleCommand({ id = "t", cmd = "export.run", args = { op = "aseprite", path = base .. ".aseprite", layers = { "front" } } })
    assert(not whole.ok and whole.error.code == "invalid_args", "aseprite refuses a filter it cannot apply")

    assertEq(#s.layers, 2, "source layers untouched")
    assertEq(#s.frames, 4, "source frames untouched")
    assert(s.layers[1].isVisible and s.layers[2].isVisible, "source visibility untouched")
    assertEq(#app.sprites, open_before, "every scratch copy was closed")
  end)

  for _, f in ipairs({ base .. ".png", base .. ".gif", base .. "-sheet.png" }) do os.remove(f) end
  for _, existing in ipairs(app.fs.listFiles(dir)) do os.remove(app.fs.joinPath(dir, existing)) end
end)

check("a failure inside a transaction reports a readable message", function()
  -- Regression: transact() used to retry the failing closure and report the
  -- second attempt's error. Aseprite can raise values that are not strings, so
  -- the agent received "function: 0x..." and could not act on it — and the
  -- mutating closure had been run twice.
  local reply = A.handleCommand({
    id = "t",
    cmd = "palette.load",
    args = { path = app.fs.joinPath(app.fs.tempPath, "ai-artist-does-not-exist.gpl") },
  })
  assert(reply.ok == false, "loading a missing palette reported success")
  assertEq(type(reply.error.message), "string", "error message type")
  assert(not reply.error.message:match("^function:"),
    "error message is a raw Lua value: " .. reply.error.message)
  assert(#reply.error.message > 10, "error message is too short to act on")
end)

check("a nil field is absent from the payload, not null", function()
  -- The rule the TypeScript side must respect: a Lua table cannot hold nil, so
  -- an unset field does not arrive as null — it does not arrive at all, and is
  -- indistinguishable from an extension too old to send it. `session.site`
  -- leaves sprite/layer/frame unset whenever nothing is open.
  local encoded = A.encodeJson({ sprite = nil, openSprites = 0 })
  assert(not encoded:find("sprite"), "a nil field reached the payload: " .. encoded)
  assert(encoded:find("openSprites"), "openSprites missing from: " .. encoded)

  local site = call("session.site")
  assert(site.openSprites ~= nil, "session.site must always report openSprites")
end)

check("exporting a gif leaves the source sprite untouched", function()
  -- GIF export converts to indexed to avoid Aseprite's quantisation dialog.
  -- That conversion must happen on a throwaway copy: doing it in place would
  -- silently change the colour mode of the document the user is working in,
  -- and every RGB colour they had would be gone on the next stroke.
  local out = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-gifmode.gif")
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    call("draw.batch", {
      paletteLock = false,
      ops = { { kind = "rect", rect = { x = 1, y = 1, width = 4, height = 4 }, fill = "#ff004d" } },
    })
    call("frame.apply", { op = "add", count = 1 })

    local open_before = #app.sprites
    call("export.run", { op = "gif", path = out })

    assert(app.fs.isFile(out), "gif was not written")
    assert(mock.colorMode == ColorMode.RGB, "the source sprite was converted in place")
    assertEq(#app.sprites, open_before, "the throwaway copy was left open")
    assert(app.sprite == mock, "the active sprite was not restored")
  end)
  os.remove(out)
end)

-- Regressions from 0.1.5. Each of these shipped as a command that reported
-- success while doing nothing, which is worse than an error: the agent moves on.

check("layer op 'group' makes a real group and adopts the named layers", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    call("layer.apply", { batch = { { op = "create", name = "arm" } } })
    call("layer.apply", { batch = { { op = "group", name = "rig", names = { "arm" } } } })

    local group, child = nil, nil
    for _, l in ipairs(mock.layers) do
      if l.name == "rig" then group = l end
    end
    assert(group, "group layer was not created")
    assert(group.isGroup, "'rig' is not a group")
    for _, l in ipairs(group.layers) do
      if l.name == "arm" then child = l end
    end
    assert(child, "'arm' was not reparented into the group")
  end)
end)

check("cel op 'link' shares one image and counts only what it linked", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    call("frame.apply", { op = "add", count = 3 })
    -- 'add' leaves the new frame active, so the frame has to be named or the
    -- paint lands on frame 4 and the whole test measures an empty cel.
    call("draw.batch", {
      frame = 1,
      ops = { { kind = "rect", rect = { x = 1, y = 1, width = 3, height = 3 }, fill = "#ff004d" } },
    })

    local layer = mock.layers[1]
    assert(layer:cel(4) == nil, "precondition: frame 4 starts empty")

    local result = call("cel.apply", { op = "link", layer = layer.name, frame = 1, frames = { 2, 3 } })
    assertEq(result.applied, 2, "linked count")

    local id = layer:cel(1).image.id
    assertEq(layer:cel(2).image.id, id, "frame 2 shares the source image")
    assertEq(layer:cel(3).image.id, id, "frame 3 shares the source image")
    assert(layer:cel(2).image:getPixel(2, 2) ~= 0, "the shared image is empty, so nothing real was linked")
    assert(layer:cel(4) == nil, "a frame outside 'frames' was linked anyway")
  end)
end)

check("cel op 'link' refuses a source frame that holds no cel", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    call("frame.apply", { op = "add", count = 2 })
    local layer = mock.layers[1]
    assert(layer:cel(2) == nil, "precondition: frame 2 starts empty")
    local ok = pcall(function()
      call("cel.apply", { op = "link", layer = layer.name, frame = 2, frames = { 3 } })
    end)
    assert(not ok, "linking from an empty frame reported success")
  end)
end)

check("validate skips hidden layers and says that it did", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    call("layer.apply", { batch = { { op = "create", name = "draft" } } })
    -- One isolated pixel: a stray by the check's own definition.
    call("draw.batch", {
      layer = "draft",
      ops = { { kind = "rect", rect = { x = 8, y = 8, width = 1, height = 1 }, fill = "#ff004d" } },
    })

    local seen = call("validate.run", { checks = { "strays" } })
    local before = 0
    for _, f in ipairs(seen.findings) do
      if f.check == "strays" then before = before + 1 end
    end
    assert(before > 0, "the stray on a visible layer was not found")

    call("layer.apply", { batch = { { op = "set", name = "draft", visible = false } } })

    local after = call("validate.run", { checks = { "strays", "layers" } })
    local strays, noted = 0, false
    for _, f in ipairs(after.findings) do
      if f.check == "strays" then strays = strays + 1 end
      if f.message:find("hidden layer") then noted = true end
    end
    assertEq(strays, 0, "a hidden layer was still scanned for strays")
    assert(noted, "validate did not report that it skipped a hidden layer")
  end)
end)

check("validate with no checks named runs the antialiasing check too", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    -- A half-transparent pixel: what a soft brush or a resize leaves behind.
    local cel = mock.cels[1]
    local img = cel.image:clone()
    img:drawPixel(3, 3, app.pixelColor.rgba(255, 0, 77, 128))
    cel.image = img

    local report = call("validate.run", {})
    local found = false
    for _, f in ipairs(report.findings) do
      if f.check == "antialiasing" then found = true end
    end
    assert(found, "the default validate run skipped the antialiasing check")
  end)
end)

check("draw ellipse reaches every edge of its box and stays symmetric, odd and even sizes", function()
  -- An even box used to come out two pixels short on each axis (4×4 → 2×2).
  for size = 3, 16 do
    withMockSprite(20, 20, ColorMode.RGB, function(mock)
      call("draw.batch", { ops = { { kind = "ellipse", rect = { x = 1, y = 2, width = size, height = size },
        color = "#000000", fill = "#000000" } } })
      local img = mock.cels[1].image
      local pos = mock.cels[1].position
      local minX, minY, maxX, maxY = math.huge, math.huge, -1, -1
      local ink = {}
      for y = 0, img.height - 1 do
        for x = 0, img.width - 1 do
          if app.pixelColor.rgbaA(img:getPixel(x, y)) > 0 then
            local gx, gy = x + pos.x, y + pos.y
            ink[gx .. "," .. gy] = true
            minX, minY = math.min(minX, gx), math.min(minY, gy)
            maxX, maxY = math.max(maxX, gx), math.max(maxY, gy)
          end
        end
      end
      assertEq(minX .. "," .. minY .. "," .. maxX .. "," .. maxY,
        1 .. "," .. 2 .. "," .. (size) .. "," .. (size + 1), "ellipse " .. size .. " bounds")
      for key in pairs(ink) do
        local x, y = key:match("(%-?%d+),(%-?%d+)")
        local mx = 1 + (size - 1) - (tonumber(x) - 1)
        assert(ink[mx .. "," .. y], "ellipse " .. size .. " is not mirror-symmetric at " .. key)
      end
    end)
  end
end)

check("shade_color pulls shadows toward blue and lights toward yellow on both sides of the wheel", function()
  -- The old fixed-direction rotation sent red shadows toward orange.
  local function arc(a, b) return math.abs(((b - a) % 360 + 540) % 360 - 180) end
  local function hue(c)
    local r, g, b = c.red / 255, c.green / 255, c.blue / 255
    local mx, mn = math.max(r, g, b), math.min(r, g, b)
    local d = mx - mn
    if mx == r then return ((g - b) / d % 6) * 60 elseif mx == g then return ((b - r) / d + 2) * 60 end
    return ((r - g) / d + 4) * 60
  end
  for _, hex in ipairs({ "#c04030", "#40a040", "#8040c0", "#3050c0", "#c0a030" }) do
    local base = A.hexToColor(hex)
    local h = hue(base)
    assert(arc(hue(A.shadeColor(base, -0.4)), 240) < arc(h, 240), hex .. " shadow did not move toward blue")
    if arc(h, 60) > 1 then
      assert(arc(hue(A.shadeColor(base, 0.4)), 60) < arc(h, 60), hex .. " light did not move toward yellow")
    end
  end
end)

check("draw ellipse row widths match the rulebook circle table", function()
  local cases = {
    { 3, 3, "3,3,3" }, { 6, 6, "4,6,6,6,6,4" }, { 10, 10, "4,8,8,10,10,10,10,8,8,4" },
    { 16, 16, "6,10,12,14,14,16,16,16,16,16,16,14,14,12,10,6" },
    { 16, 8, "8,12,14,16,16,14,12,8" }, { 32, 16, "12,18,24,26,28,30,32,32,32,32,30,28,26,24,18,12" },
  }
  for _, c in ipairs(cases) do
    withMockSprite(40, 20, ColorMode.RGB, function(mock)
      call("draw.batch", { ops = { { kind = "ellipse", rect = { x = 0, y = 0, width = c[1], height = c[2] },
        color = "#000000", fill = "#000000" } } })
      local img, pos = mock.cels[1].image, mock.cels[1].position
      local rows = {}
      for y = 0, c[2] - 1 do
        local w = 0
        for x = 0, c[1] - 1 do
          local ix, iy = x - pos.x, y - pos.y
          if ix >= 0 and iy >= 0 and ix < img.width and iy < img.height
             and app.pixelColor.rgbaA(img:getPixel(ix, iy)) > 0 then w = w + 1 end
        end
        rows[#rows + 1] = w
      end
      assertEq(table.concat(rows, ","), c[3], c[1] .. "x" .. c[2] .. " row widths")
    end)
  end
end)

-- New behaviour added alongside the op contract: find_layer's group/child
-- path resolution, look.onion, cel tween/oscillate, sprite_manage slices,
-- palette.extract, transform outline side/diagonals, validate 'expect', and
-- layer duplicate toSprite.

check("find_layer refuses an ambiguous bare name but resolves a group path", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    call("layer.apply", { batch = {
      { op = "create", name = "armA" },
      { op = "create", name = "armB" },
    } })
    call("layer.apply", { batch = { { op = "group", name = "left", names = { "armA" } } } })
    call("layer.apply", { batch = { { op = "group", name = "right", names = { "armB" } } } })
    call("layer.apply", { batch = {
      { op = "rename", name = "armA", newName = "arm" },
      { op = "rename", name = "armB", newName = "arm" },
    } })

    local reply = A.handleCommand({
      id = "t", cmd = "layer.apply",
      args = { batch = { { op = "set", name = "arm", visible = false } } },
    })
    assert(reply.ok == false, "a bare name matching two layers must be refused")
    assertEq(reply.error.code, "invalid_args", "error code")
    assert(reply.error.message:find("ambiguous"), "message should say ambiguous: " .. tostring(reply.error.message))
    assert(reply.error.message:find("left/arm"), "message should list the left/arm path")
    assert(reply.error.message:find("right/arm"), "message should list the right/arm path")

    call("layer.apply", { batch = { { op = "set", name = "left/arm", visible = false } } })
    local leftArm, rightArm = nil, nil
    for _, group in ipairs(mock.layers) do
      if group.isGroup then
        for _, l in ipairs(group.layers) do
          if group.name == "left" then leftArm = l end
          if group.name == "right" then rightArm = l end
        end
      end
    end
    assert(leftArm and not leftArm.isVisible, "left/arm should now be hidden")
    assert(rightArm and rightArm.isVisible, "right/arm must be untouched")
  end)
end)

check("cel op 'tween' interpolates position with easing and creates missing cels", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    local layer = mock.layers[1]
    call("draw.batch", { layer = layer.name, frame = 1,
      ops = { { kind = "pixels", color = "#ff004d", points = { { x = 1, y = 1 } } } } })
    call("frame.apply", { op = "add", count = 3 })
    assert(layer:cel(2) == nil, "precondition: frame 2 starts empty")

    local result = call("cel.apply", {
      op = "tween", layer = layer.name, fromFrame = 1, toFrame = 4,
      property = "position", to = { x = 4, y = 4 }, easing = "linear",
    })
    assertEq(#result.frames, 4, "frames touched")
    assertEq(result.frames[1].x, 0, "fromFrame keeps its start position")
    -- linear, span 3: frame 2 is t=1/3 -> 4*1/3=1.33 -> floor(+0.5)=1; frame 3 is t=2/3 -> 2.67 -> 3
    assertEq(result.frames[2].x, 1, "linear interpolation at frame 2")
    assertEq(result.frames[3].x, 3, "linear interpolation at frame 3")
    assertEq(result.frames[4].x, 4, "toFrame lands exactly on `to`")
    assertEq(result.frames[4].y, 4, "toFrame lands exactly on `to`")

    assert(layer:cel(2) ~= nil, "tween should have created the missing frame-2 cel")
    assert(layer:cel(3) ~= nil, "tween should have created the missing frame-3 cel")
    assert(layer:cel(2).image:getPixel(1, 1) ~= 0, "the created cel should copy the source pixels")
  end)
end)

check("cel op 'tween' interpolates opacity and refuses toFrame <= fromFrame", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    local layer = mock.layers[1]
    call("draw.batch", { layer = layer.name, frame = 1,
      ops = { { kind = "pixels", color = "#ff004d", points = { { x = 1, y = 1 } } } } })
    call("frame.apply", { op = "add", count = 1 })

    local result = call("cel.apply", {
      op = "tween", layer = layer.name, fromFrame = 1, toFrame = 2,
      property = "opacity", to = 0, easing = "linear",
    })
    assertEq(result.frames[1].opacity, 255, "fromFrame keeps its start opacity")
    assertEq(result.frames[2].opacity, 0, "toFrame lands exactly on `to`")

    local reply = A.handleCommand({ id = "t", cmd = "cel.apply", args = {
      op = "tween", layer = layer.name, fromFrame = 2, toFrame = 2,
      property = "opacity", to = 0,
    } })
    assert(reply.ok == false, "toFrame equal to fromFrame must be refused")
    assertEq(reply.error.code, "invalid_args", "error code")
  end)
end)

check("cel op 'oscillate' adds a sinusoidal position offset and creates missing cels", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    local layer = mock.layers[1]
    call("draw.batch", { layer = layer.name, frame = 1,
      ops = { { kind = "pixels", color = "#ff004d", points = { { x = 2, y = 2 } } } } })
    call("frame.apply", { op = "add", count = 3 })

    local result = call("cel.apply", {
      op = "oscillate", layer = layer.name, fromFrame = 1, toFrame = 4,
      amplitudeX = 4, amplitudeY = 0, period = 4, phase = 0,
    })
    assertEq(#result.frames, 4, "frames touched")
    assertEq(result.frames[1].x, 0, "i=0: sin(0) offset is 0")
    assertEq(result.frames[2].x, 4, "i=1: sin(pi/2) offset is +amplitude")
    assertEq(result.frames[3].x, 0, "i=2: sin(pi) offset is 0")
    assertEq(result.frames[4].x, -4, "i=3: sin(3pi/2) offset is -amplitude")
    assert(layer:cel(2) ~= nil and layer:cel(3) ~= nil and layer:cel(4) ~= nil,
      "oscillate should have created every missing cel")
  end)
end)

check("cel op 'oscillate' refuses a period below 2", function()
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    local layer = mock.layers[1]
    call("draw.batch", { layer = layer.name, frame = 1,
      ops = { { kind = "pixels", color = "#ff004d", points = { { x = 2, y = 2 } } } } })
    call("frame.apply", { op = "add", count = 1 })
    local reply = A.handleCommand({ id = "t", cmd = "cel.apply", args = {
      op = "oscillate", layer = layer.name, fromFrame = 1, toFrame = 2, period = 1,
    } })
    assert(reply.ok == false, "a period below 2 must be refused")
    assertEq(reply.error.code, "invalid_args", "error code")
  end)
end)

check("look.onion composites ghosts oldest-first and leaves the site untouched", function()
  local out = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-onion.png")
  withMockSprite(8, 8, ColorMode.RGB, function(mock)
    local layer = mock.layers[1]
    call("draw.batch", { layer = layer.name, frame = 1,
      ops = { { kind = "pixels", color = "#ff004d", points = { { x = 1, y = 1 } } } } })
    call("frame.apply", { op = "add", count = 3 })
    call("draw.batch", { layer = layer.name, frame = 3,
      ops = { { kind = "pixels", color = "#29adff", points = { { x = 5, y = 5 } } } } })

    local beforeLayer = app.layer and app.layer.name or nil
    local beforeFrame = app.frame and app.frame.frameNumber or nil
    local openBefore = #app.sprites

    local result = call("look.onion", { frame = 2, framesBefore = 1, framesAfter = 1, path = out })
    assertEq(result.frame, 2, "target frame")
    assertEq(#result.frames, 3, "3 frames composited")
    assertEq(result.frames[1], 1, "first frame in the composite")
    assertEq(result.frames[2], 2, "target frame is included")
    assertEq(result.frames[3], 3, "last frame in the composite")
    assert(app.fs.isFile(out), "onion png was not written")
    assertEq(#app.sprites, openBefore, "the scratch sprite was not closed")
    assertEq(app.layer and app.layer.name or nil, beforeLayer, "active layer changed")
    assertEq(app.frame and app.frame.frameNumber or nil, beforeFrame, "active frame changed")
  end)
  os.remove(out)
end)

-- `layer` was declared on look and ignored by onion and filmstrip. Over an
-- opaque background that made onion useless: the target frame covered every
-- ghost, so a moving prop never showed its neighbours.
check("look.onion and look.filmstrip with layer show only that layer, ghosts visible over a backdrop", function()
  local out = app.fs.joinPath(app.fs.tempPath, "ai-artist-test-onion-layer.png")
  withMockSprite(8, 1, ColorMode.RGB, function(mock)
    local backdrop = mock.layers[1]
    backdrop.name = "sky"
    local prop = mock:newLayer()
    prop.name = "prop"
    call("frame.apply", { op = "add", count = 1 })
    for f = 1, 2 do
      call("draw.batch", { layer = "sky", frame = f, paletteLock = false,
        ops = { { kind = "rect", rect = { x = 0, y = 0, width = 8, height = 1 }, color = "#29adff", fill = "#29adff" } } })
      call("draw.batch", { layer = "prop", frame = f, paletteLock = false,
        ops = { { kind = "pixels", color = "#ff004d", points = { { x = f * 3, y = 0 } } } } })
    end
    local function pixels()
      local img = Image{ fromFile = out }
      local alpha = {}
      for x = 0, img.width - 1, img.width // 8 do alpha[#alpha + 1] = app.pixelColor.rgbaA(img:getPixel(x, 0)) end
      return table.concat(alpha, ",")
    end

    call("look.onion", { frame = 2, framesBefore = 1, framesAfter = 0, layer = "prop", path = out, scale = 1 })
    assertEq(pixels(), "0,0,0,90,0,0,255,0", "the frame-1 ghost at x=3, the target at x=6, sky left out")
    call("look.onion", { frame = 2, framesBefore = 1, framesAfter = 0, path = out, scale = 1 })
    assertEq(pixels(), "255,255,255,255,255,255,255,255", "without layer the opaque sky is composited")

    call("look.filmstrip", { layer = "prop", path = out, scale = 1 })
    local strip = Image{ fromFile = out }
    assertEq(app.pixelColor.rgbaR(strip:getPixel(0, 0)), 64, "filmstrip cell 1 shows the gap grey, not sky, at x=0")
  end)
  os.remove(out)
end)

check("sprite.manage slice_create/update/delete manage slices with center and pivot", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    local created = call("sprite.manage", {
      op = "slice_create", name = "icon",
      bounds = { x = 1, y = 1, width = 8, height = 8 },
      center = { x = 1, y = 1, width = 6, height = 6 },
      pivot = { x = 4, y = 4 },
    })
    assertEq(created.slice.name, "icon", "slice name")
    assertEq(created.slice.center.width, 6, "center width")
    assertEq(created.slice.pivot.x, 4, "pivot x")
    assertEq(#mock.slices, 1, "slice was not actually added to the sprite")

    local dupReply = A.handleCommand({ id = "t", cmd = "sprite.manage", args = {
      op = "slice_create", name = "icon", bounds = { x = 0, y = 0, width = 4, height = 4 },
    } })
    assert(dupReply.ok == false, "creating a slice with an existing name must be refused")
    assertEq(dupReply.error.code, "invalid_args", "error code")

    local updated = call("sprite.manage", { op = "slice_update", name = "icon", pivot = { x = 5, y = 5 } })
    assertEq(updated.slice.pivot.x, 5, "pivot was updated")
    assertEq(updated.slice.center.width, 6, "an untouched field should survive an update")

    local info = call("sprite.info", { includeSlices = true })
    assertEq(#info.slices, 1, "sprite.info slice count")
    assertEq(info.slices[1].pivot.x, 5, "sprite.info should report the updated pivot")
    assertEq(info.slices[1].center.width, 6, "sprite.info should report the center")

    call("sprite.manage", { op = "slice_delete", name = "icon" })
    assertEq(#mock.slices, 0, "slice was not actually removed")

    local missingReply = A.handleCommand({ id = "t", cmd = "sprite.manage", args = { op = "slice_delete", name = "icon" } })
    assert(missingReply.ok == false, "deleting an already-gone slice must be refused, not no-op")
    assertEq(missingReply.error.code, "invalid_args", "error code")
  end)
end)

check("palette.extract quantizes the art into a fresh palette bounded by maxColors", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    call("draw.batch", {
      paletteLock = false,
      ops = {
        { kind = "rect", rect = { x = 0, y = 0, width = 8, height = 8 }, fill = "#ff0000" },
        { kind = "rect", rect = { x = 8, y = 0, width = 8, height = 8 }, fill = "#00ff00" },
        { kind = "rect", rect = { x = 0, y = 8, width = 8, height = 8 }, fill = "#0000ff" },
      },
    })
    local result = call("palette.extract", { maxColors = 4 })
    assert(#result.colors > 0, "extract found no colours")
    assert(#result.colors <= 4, "extract exceeded maxColors")
  end)
end)

check("palette.extract refuses a non-RGB sprite", function()
  withMockSprite(8, 8, ColorMode.INDEXED, function()
    local reply = A.handleCommand({ id = "t", cmd = "palette.extract", args = {} })
    assert(reply.ok == false, "extract on an indexed sprite reported success")
    assertEq(reply.error.code, "invalid_args", "error code")
  end)
end)

check("transform outline 'side' and 'diagonals' each produce a distinct result", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    local layer = mock.layers[1]
    -- A plus/cross: the centre pixel's orthogonal neighbours are all opaque
    -- (4-neighbour 'inside' does not touch it) but its diagonal corners are
    -- transparent (8-neighbour 'inside' does) -- the shape that tells all 4
    -- combinations apart from each other.
    local plus = {
      { x = 5, y = 4 }, { x = 4, y = 5 }, { x = 5, y = 5 }, { x = 6, y = 5 }, { x = 5, y = 6 },
    }
    local seen = {}
    for _, combo in ipairs({
      { side = "outside", diagonals = false },
      { side = "outside", diagonals = true },
      { side = "inside", diagonals = false },
      { side = "inside", diagonals = true },
    }) do
      call("cel.apply", { op = "clear", layer = layer.name, frame = 1 })
      call("draw.batch", { layer = layer.name, frame = 1, ops = { { kind = "pixels", color = "#ff004d", points = plus } } })
      local result = call("transform.apply", {
        op = "outline", layer = layer.name, frame = 1, color = "#29adff",
        side = combo.side, diagonals = combo.diagonals,
      })
      assert(not seen[result.pixelsChanged],
        "side=" .. combo.side .. " diagonals=" .. tostring(combo.diagonals) ..
        " produced the same pixelsChanged (" .. result.pixelsChanged .. ") as an earlier combination")
      seen[result.pixelsChanged] = true
    end
  end)
end)

check("transform outline defaults match the pre-existing side='outside',diagonals=false behaviour", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    local layer = mock.layers[1]
    call("draw.batch", { layer = layer.name, frame = 1, ops = { { kind = "pixels", color = "#ff004d", points = { { x = 4, y = 4 } } } } })
    local explicit = call("transform.apply", {
      op = "outline", layer = layer.name, frame = 1, color = "#29adff", side = "outside", diagonals = false,
    })
    call("cel.apply", { op = "clear", layer = layer.name, frame = 1 })
    call("draw.batch", { layer = layer.name, frame = 1, ops = { { kind = "pixels", color = "#ff004d", points = { { x = 4, y = 4 } } } } })
    local defaulted = call("transform.apply", { op = "outline", layer = layer.name, frame = 1, color = "#29adff" })
    assertEq(defaulted.pixelsChanged, explicit.pixelsChanged, "omitting side/diagonals should match side='outside',diagonals=false")
    assertEq(defaulted.bounds.width, explicit.bounds.width, "omitting side/diagonals should grow the cel the same way")
  end)
end)

check("validate.run 'expect' flags frames outside layerFrames and overlapping mustNotOverlap layers", function()
  withMockSprite(16, 16, ColorMode.RGB, function(mock)
    local layerA = mock.layers[1].name
    call("layer.apply", { batch = { { op = "create", name = "b" } } })
    call("draw.batch", { layer = layerA, frame = 1, ops = { { kind = "pixels", color = "#ff004d", points = { { x = 5, y = 5 } } } } })
    call("frame.apply", { op = "add", count = 3 })

    local mismatch = call("validate.run", { expect = { layerFrames = { [layerA] = { { 2, 4 } } } } })
    local findings = {}
    for _, f in ipairs(mismatch.findings) do
      if f.check == "animation" and f.layer == layerA then findings[#findings + 1] = f end
    end
    assertEq(#findings, 4, "1 unexpected (frame 1) + 3 missing (frames 2-4)")
    for _, f in ipairs(findings) do assertEq(f.check, "animation", "check name") end

    local matched = call("validate.run", { expect = { layerFrames = { [layerA] = { { 1, 1 } } } } })
    local matchedCount = 0
    for _, f in ipairs(matched.findings) do
      if f.check == "animation" and f.layer == layerA then matchedCount = matchedCount + 1 end
    end
    assertEq(matchedCount, 0, "a correct expectation should report nothing")

    call("draw.batch", { layer = "b", frame = 1, ops = { { kind = "pixels", color = "#29adff", points = { { x = 5, y = 5 } } } } })
    local overlap = call("validate.run", { expect = { mustNotOverlap = { { layerA, "b" } } } })
    local overlapFindings = {}
    for _, f in ipairs(overlap.findings) do
      if f.check == "layers" and f.frame == 1 then overlapFindings[#overlapFindings + 1] = f end
    end
    assert(#overlapFindings > 0, "the shared opaque pixel on frame 1 should have been reported")
    assertEq(overlapFindings[1].at.x, 5, "overlap coordinate x")
    assertEq(overlapFindings[1].at.y, 5, "overlap coordinate y")
  end)
end)

check("layer op 'duplicate' with toSprite copies cels, suffixes name clashes, reports dropped frames", function()
  local previous = app.sprite
  local source = Sprite(8, 8, ColorMode.RGB)
  app.sprite = source
  local sourceLayerName = source.layers[1].name
  call("draw.batch", { layer = sourceLayerName, frame = 1,
    ops = { { kind = "pixels", color = "#ff004d", points = { { x = 1, y = 1 } } } } })
  call("frame.apply", { op = "add", count = 3 })
  for f = 2, 4 do call("cel.apply", { op = "create", layer = sourceLayerName, frame = f }) end

  -- A brand-new sprite's default layer is also named the same as a source's
  -- default layer, which is exactly the name clash 'duplicate' has to suffix.
  local target = Sprite(8, 8, ColorMode.RGB)

  local ok, err = pcall(function()
    local dup = call("layer.apply", {
      sprite = "#" .. source.id, op = "duplicate", name = sourceLayerName, toSprite = "#" .. target.id,
    })
    local record = dup.duplicated and dup.duplicated[1]
    assert(record, "duplicate with toSprite should report a duplicated[] entry")
    assertEq(record.sourceLayer, sourceLayerName, "sourceLayer")
    assertEq(record.framesDropped, 3, "3 of 4 source frames exceed the target's single frame")
    assert(record.name ~= sourceLayerName, "the copy must be renamed on a name clash")
    assertEq(record.toSprite, "#" .. target.id, "toSprite reports the stable id")

    local found, count = nil, 0
    for _, l in ipairs(target.layers) do
      if l.name == sourceLayerName then count = count + 1 end
      if l.name == record.name then found = l end
    end
    assertEq(count, 1, "the original layer in the target must be untouched")
    assert(found, "the renamed copy should actually exist in the target")
    assert(found:cel(1) ~= nil, "the copy should carry the source's frame-1 cel")
    assert(found:cel(2) == nil, "frames beyond the target's frame count must not appear")
  end)

  pcall(function() source:close() end)
  pcall(function() target:close() end)
  if previous then pcall(function() app.sprite = previous end) end
  if not ok then error(err, 0) end
end)

--- Index 0 is black and, off a Background layer, transparent. `twin` puts an
--- opaque black at index 2.
local function setIndexedPalette(s, twin)
  local pal = Palette(4)
  pal:setColor(0, Color{ r = 0, g = 0, b = 0 })
  pal:setColor(1, Color{ r = 255, g = 0, b = 0 })
  pal:setColor(2, twin and Color{ r = 0, g = 0, b = 0 } or Color{ r = 40, g = 40, b = 40 })
  pal:setColor(3, Color{ r = 0, g = 0, b = 255 })
  s:setPalette(pal)
end

local function drawPixel(color, x)
  return call("draw.batch", { layer = app.sprite.layers[1].name, frame = 1,
    ops = { { kind = "pixels", color = color, points = { { x = x, y = 0 } } } } })
end

local function indexAt(s, x, y)
  local cel = s.layers[1]:cel(1)
  return cel.image:getPixel(x - cel.position.x, y - cel.position.y)
end

check("painting the transparent index's colour on an indexed sprite paints, not erases", function()
  withMockSprite(4, 4, ColorMode.INDEXED, function(mock)
    setIndexedPalette(mock, true)
    local drawn = drawPixel("#000000", 0)
    assertEq(indexAt(mock, 0, 0), 2, "black must use its opaque entry; index")
    assertEq(#drawn.colorsSnapped, 0, "an exact match is not a snap; reports")

    drawPixel("#ff0000", 1)
    call("recolor.apply", { op = "replace", layer = mock.layers[1].name, frame = 1,
      from = "#ff0000", to = "#000000" })
    assertEq(indexAt(mock, 1, 0), 2, "recolor to black; index")
  end)
  withMockSprite(4, 4, ColorMode.INDEXED, function(mock)
    setIndexedPalette(mock, true)
    drawPixel("#ff0000", 1)
    call("transform.apply", { op = "outline", layer = mock.layers[1].name, frame = 1, color = "#000000" })
    assertEq(indexAt(mock, 0, 0), 2, "black outline; index")
  end)
end)

check("an indexed sprite reports the colour it had to use instead", function()
  withMockSprite(4, 4, ColorMode.INDEXED, function(mock)
    setIndexedPalette(mock, false)
    local name = mock.layers[1].name
    local drawn = drawPixel("#000000", 0)
    assertEq(indexAt(mock, 0, 0), 2, "nearest opaque entry; index")
    assertEq(#drawn.colorsSnapped, 1, "reports")
    assertEq(drawn.colorsSnapped[1].to, "#282828", "reported colour")

    drawPixel("#ff0000", 1)
    local recoloured = call("recolor.apply", { op = "replace", layer = name, frame = 1,
      from = "#ff0000", to = "#000000" })
    assertEq(recoloured.mapping[1].to, "#282828", "recolor mapping")
    local outlined = call("transform.apply", { op = "outline", layer = name, frame = 1, color = "#000000" })
    assertEq(outlined.colorsSnapped[1].to, "#282828", "outline report")
  end)
end)

check("a Background layer still paints with the transparent index", function()
  withMockSprite(4, 4, ColorMode.INDEXED, function(mock)
    setIndexedPalette(mock, false)
    drawPixel("#ff0000", 1)
    app.command.BackgroundFromLayer()
    assert(mock.layers[1].isBackground, "test setup: the layer is not a Background")
    local drawn = drawPixel("#000000", 1)
    assertEq(indexAt(mock, 1, 0), 0, "index 0 is an ordinary colour here; index")
    assertEq(#drawn.colorsSnapped, 0, "reports")
  end)
end)

check("layer op 'duplicate' with toSprite keeps colours across colour modes and palettes", function()
  local previous = app.sprite
  local open = {}
  local function new(mode)
    local s = Sprite(4, 1, mode)
    open[#open + 1] = s
    return s
  end
  local function shownAt(s, layerName, x)
    local layer
    for _, l in ipairs(s.layers) do if l.name == layerName then layer = l end end
    local flat = Image(s.width, s.height, ColorMode.RGB)
    for _, l in ipairs(s.layers) do l.isVisible = l == layer end
    flat:drawSprite(s, 1)
    local pc, v = app.pixelColor, flat:getPixel(x, 0)
    if pc.rgbaA(v) == 0 then return "empty" end
    return string.format("#%02x%02x%02x/%d", pc.rgbaR(v), pc.rgbaG(v), pc.rgbaB(v), pc.rgbaA(v))
  end
  local function duplicate(from, to)
    return call("layer.apply", { sprite = "#" .. from.id, op = "duplicate",
      name = from.layers[1].name, toSprite = "#" .. to.id }).duplicated[1]
  end

  local ok, err = pcall(function()
    local source = new(ColorMode.INDEXED)
    app.sprite = source
    setIndexedPalette(source, true)
    drawPixel("#ff0000", 1)
    drawPixel("#000000", 2)

    local rgb = new(ColorMode.RGB)
    local copy = duplicate(source, rgb)
    assertEq(shownAt(rgb, copy.name, 0), "empty", "indexed to RGB, transparent")
    assertEq(shownAt(rgb, copy.name, 1), "#ff0000/255", "indexed to RGB, red")
    assertEq(shownAt(rgb, copy.name, 2), "#000000/255", "indexed to RGB, black")
    assert(copy.colorsSnapped == nil, "an exact copy reported shifted colours")

    -- Same colours, other slots; and no opaque black, only #282828.
    local reordered = new(ColorMode.INDEXED)
    setIndexedPalette(reordered, false)
    local pal = Palette(reordered.palettes[1])
    pal:setColor(1, Color{ r = 0, g = 0, b = 255 })
    pal:setColor(3, Color{ r = 255, g = 0, b = 0 })
    reordered:setPalette(pal)
    copy = duplicate(source, reordered)
    assertEq(shownAt(reordered, copy.name, 0), "empty", "between palettes, transparent")
    assertEq(shownAt(reordered, copy.name, 1), "#ff0000/255", "between palettes, red")
    assertEq(shownAt(reordered, copy.name, 2), "#282828/255", "between palettes, black")
    assertEq(#copy.colorsSnapped, 1, "between palettes, reports")

    -- And back: RGB into an indexed sprite.
    local back = new(ColorMode.INDEXED)
    setIndexedPalette(back, true)
    app.sprite = rgb
    call("draw.batch", { layer = rgb.layers[1].name, frame = 1, paletteLock = false,
      ops = { { kind = "pixels", color = "#0000ff", points = { { x = 3, y = 0 } } } } })
    copy = duplicate(rgb, back)
    assertEq(shownAt(back, copy.name, 0), "empty", "RGB to indexed, transparent")
    assertEq(shownAt(back, copy.name, 3), "#0000ff/255", "RGB to indexed, blue")
    assert(copy.colorsSnapped == nil, "RGB to indexed reported exact colours")

    rgb.layers[1]:cel(1).image:drawPixel(3 - rgb.layers[1]:cel(1).position.x, 0,
      app.pixelColor.rgba(0, 0, 255, 128))
    copy = duplicate(rgb, back)
    assertEq(copy.colorsSnapped and copy.colorsSnapped[1].from, "#0000ff80", "lost alpha is reported; from")

    -- On a Background layer index 0 is paint, not a hole.
    app.sprite = source
    app.layer = source.layers[1]
    app.command.BackgroundFromLayer()
    assert(source.layers[1].isBackground, "test setup: the layer is not a Background")
    drawPixel("#000000", 0)
    assertEq(indexAt(source, 0, 0), 0, "test setup: black on a Background; index")
    local fromBackground = new(ColorMode.RGB)
    copy = duplicate(source, fromBackground)
    assertEq(shownAt(fromBackground, copy.name, 0), "#000000/255", "Background index 0")
  end)

  for _, s in ipairs(open) do pcall(function() s:close() end) end
  if previous then pcall(function() app.sprite = previous end) end
  if not ok then error(err, 0) end
end)

sprite:close()

print("")
print(passed .. " passed, " .. failed .. " failed")
for _, f in ipairs(failures) do print("  " .. f) end
-- Aseprite's Lua sandbox has no os.exit, so the runner greps for this line.
print(failed == 0 and "RESULT: PASS" or "RESULT: FAIL")
