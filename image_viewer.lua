-- ============================================================
--  image_viewer.lua  –  OpenComputers Advanced Image Display
--  Features: disk auto-load, slideshow, animated sprites
--
--  Requires: T2+ GPU + T2+ Screen (T3 recommended)
--
--  CONTROLS:
--    Q          – quit
--    Left/Right – previous / next image (slideshow)
--    Space      – pause / resume
--    R          – reload images from disk
-- ============================================================

local component = require("component")
local event     = require("event")
local keyboard  = require("keyboard")
local term      = require("term")
local fs        = require("filesystem")
local os        = require("os")

if not component.isAvailable("gpu") then
  io.stderr:write("ERROR: No GPU attached.\n"); return
end

local gpu = component.gpu
local sw, sh = gpu.getResolution()

-- ─────────────────────────────────────────────────────────────
--  CONFIG  (edit to taste)
-- ─────────────────────────────────────────────────────────────
local CFG = {
  imageDir       = "/home/images/",  -- folder scanned for *.img files
  slideshowDelay = 5,                -- seconds between slides (0 = manual)
  animFPS        = 8,                -- frames per second for animations
  centre         = true,             -- centre images on screen
}

-- ─────────────────────────────────────────────────────────────
--  RENDERER  (half-block trick: ▀ packs 2 pixel rows per char row)
-- ─────────────────────────────────────────────────────────────
local function drawImage(img, ox, oy)
  if not img or #img == 0 then return end
  for charRow = 0, math.ceil(#img / 2) - 1 do
    local t = charRow * 2 + 1
    local b = charRow * 2 + 2
    for col = 1, #img[1] do
      gpu.setForeground((img[t] and img[t][col]) or 0x000000)
      gpu.setBackground((img[b] and img[b][col]) or 0x000000)
      gpu.set(ox + col - 1, oy + charRow, "\226\150\128")  -- UTF-8 ▀
    end
  end
  gpu.setForeground(0xFFFFFF)
  gpu.setBackground(0x000000)
end

local function clearScreen()
  gpu.setBackground(0x000000)
  gpu.fill(1, 1, sw, sh, " ")
end

local function centreOf(img)
  local iw = (img[1] and #img[1]) or 0
  local ih = math.ceil(#img / 2)
  return math.floor((sw - iw) / 2) + 1,
         math.floor((sh - ih) / 2) + 1
end

local function statusBar(msg)
  gpu.setForeground(0x000000)
  gpu.setBackground(0xAAAAAA)
  local s = msg .. string.rep(" ", sw - #msg)
  gpu.set(1, sh, s:sub(1, sw))
  gpu.setForeground(0xFFFFFF)
  gpu.setBackground(0x000000)
end

-- ─────────────────────────────────────────────────────────────
--  .IMG FILE FORMAT
--
--  Plain text produced by image_to_lua.py --format img
--
--  Header line:  W H [F]          (width, height, optional frame count)
--  Then H lines of W space-separated hex values per frame.
--  Frames are separated by a blank line.
--
--  Example (2×2, 1 frame):
--    2 2 1
--    FF0000 00FF00
--    0000FF FFFFFF
-- ─────────────────────────────────────────────────────────────
local function loadImg(path)
  local f = io.open(path, "r")
  if not f then return nil, "cannot open" end

  local hdr = f:read("*l")
  if not hdr then f:close(); return nil, "empty file" end

  local W, H, F = hdr:match("(%d+)%s+(%d+)%s*(%d*)")
  W, H, F = tonumber(W), tonumber(H), tonumber(F) or 1
  if not (W and H) then f:close(); return nil, "bad header" end

  local frames = {}
  for fi = 1, F do
    local frame = {}
    local rowsRead = 0
    while rowsRead < H do
      local line = f:read("*l")
      if line == nil then break end
      line = line:match("^%s*(.-)%s*$")       -- trim
      if line ~= "" then
        local row = {}
        for hex in line:gmatch("%S+") do
          row[#row + 1] = tonumber(hex, 16) or 0
        end
        frame[#frame + 1] = row
        rowsRead = rowsRead + 1
      end
    end
    frames[fi] = frame
    -- skip blank separator
    if fi < F then f:read("*l") end
  end

  f:close()
  return frames
end

-- ─────────────────────────────────────────────────────────────
--  BUILT-IN DEMO  (2-frame blinking creeper)
-- ─────────────────────────────────────────────────────────────
local function makeDemo()
  local G, K, W = 0x00AA00, 0x000000, 0xFFFFFF
  local function make(eyeInner)
    return {
      {G,G,G,G,G,G,G,G,G,G,G,G,G,G,G,G},
      {G,G,K,eyeInner,G,G,K,eyeInner,G,K,eyeInner,G,G,K,eyeInner,G},
      {G,G,K,K,G,G,K,K,G,K,K,G,G,K,K,G},
      {G,G,G,G,G,G,G,G,G,G,G,G,G,G,G,G},
      {G,G,G,K,K,K,K,K,K,K,K,K,K,G,G,G},
      {G,G,K,K,K,G,G,K,K,G,G,K,K,K,G,G},
      {G,G,K,K,K,G,G,K,K,G,G,K,K,K,G,G},
      {G,G,G,K,K,K,K,K,K,K,K,K,K,G,G,G},
      {G,G,G,G,K,K,G,G,G,G,K,K,G,G,G,G},
      {G,G,G,G,G,G,G,G,G,G,G,G,G,G,G,G},
    }
  end
  return { make(K), make(W) }   -- closed eyes, open eyes
end

-- ─────────────────────────────────────────────────────────────
--  STATE
-- ─────────────────────────────────────────────────────────────
local S = {
  files      = {},
  fileIdx    = 1,
  frames     = {},
  frameIdx   = 1,
  paused     = false,
  mode       = "slide",   -- "slide" | "anim"
  lastTick   = os.time(),
  demo       = false,
}

local function loadCurrent()
  if S.demo then
    S.frames = makeDemo(); S.mode = "anim"; return
  end
  local frames, err = loadImg(S.files[S.fileIdx])
  if not frames then
    statusBar("Load error: " .. (err or "?")); os.sleep(1)
    S.frames = makeDemo(); S.mode = "anim"; return
  end
  S.frames   = frames
  S.frameIdx = 1
  S.mode     = (#frames > 1) and "anim" or "slide"
end

local function reload()
  if not fs.exists(CFG.imageDir) then fs.makeDirectory(CFG.imageDir) end
  S.files = {}
  for name in fs.list(CFG.imageDir) do
    if name:match("%.img$") then S.files[#S.files+1] = CFG.imageDir..name end
  end
  table.sort(S.files)

  if #S.files == 0 then
    S.demo = true; S.frames = makeDemo(); S.mode = "anim"
  else
    S.demo = false
    S.fileIdx = math.min(S.fileIdx, #S.files)
    loadCurrent()
  end
  S.frameIdx = 1
  S.lastTick = os.time()
end

local function render()
  local fr = S.frames[S.frameIdx]
  if not fr then return end
  clearScreen()
  local ox, oy = CFG.centre and centreOf(fr) or 1, 1
  drawImage(fr, ox, oy)

  local name = S.demo
    and ("DEMO  –  put *.img files in " .. CFG.imageDir)
    or  fs.name(S.files[S.fileIdx])
  local si = (#S.files > 1) and (" ["..S.fileIdx.."/"..#S.files.."]") or ""
  local fi = (#S.frames > 1) and (" f"..S.frameIdx.."/"..#S.frames)  or ""
  local pi = S.paused and " [PAUSED]" or ""
  statusBar(name..si..fi..pi.."   ←/→  SPACE  R  Q")
end

-- ─────────────────────────────────────────────────────────────
--  AUTO-ADVANCE
-- ─────────────────────────────────────────────────────────────
local function tick()
  if S.paused then return end
  local now  = os.time()
  -- OC os.time() is in game ticks (20/s)
  if S.mode == "anim" and #S.frames > 1 then
    if now - S.lastTick >= (20 / CFG.animFPS) then
      S.frameIdx = (S.frameIdx % #S.frames) + 1
      S.lastTick = now
      render()
    end
  elseif S.mode == "slide" and CFG.slideshowDelay > 0 and #S.files > 1 then
    if now - S.lastTick >= CFG.slideshowDelay * 20 then
      S.fileIdx  = (S.fileIdx % #S.files) + 1
      S.lastTick = now
      loadCurrent(); render()
    end
  end
end

-- ─────────────────────────────────────────────────────────────
--  MAIN
-- ─────────────────────────────────────────────────────────────
term.clear()
reload()
render()

while true do
  local ev, _, _, code = event.pull(0.05, "key_down")
  if ev == "key_down" then
    local K = keyboard.keys
    if     code == K.q     then break
    elseif code == K.space then S.paused = not S.paused; render()
    elseif code == K.r     then reload(); render()
    elseif code == K.right and #S.files > 1 then
      S.fileIdx = (S.fileIdx % #S.files) + 1
      S.lastTick = os.time(); loadCurrent(); render()
    elseif code == K.left  and #S.files > 1 then
      S.fileIdx = ((S.fileIdx - 2) % #S.files) + 1
      S.lastTick = os.time(); loadCurrent(); render()
    end
  end
  tick()
end

clearScreen()
gpu.setForeground(0xFFFFFF)
gpu.setBackground(0x000000)
term.setCursor(1, 1)
print("Bye!")
