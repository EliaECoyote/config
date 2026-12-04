local hs = hs

local ALACRITTY = "/Applications/Alacritty.app/Contents/MacOS/alacritty"
local SHELL = os.getenv("SHELL") or "/bin/zsh"
local POLL = 0.01
local KEY_DELAY_US = 10000
local SIZE = 3 / 4
local RESTORE_DELAY = 0.3
local TEXT = "public.utf8-plain-text"
local TRANSIENT, CONCEALED = "org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType"
-- Alacritty cell and title bar size in points, measured with font.size 17 and padding 5 from alacritty.toml.
local CELL_W, CELL_H, TITLE_H, PAD = 10, 21, 28, 5

local loginEnv, restoreTimer

-- waitUntil keeps its own timer alive; an unstored hs.timer.doAfter can be garbage collected.
local function waitFor(pred, timeout, fn)
  local deadline = hs.timer.secondsSinceEpoch() + timeout
  hs.timer.waitUntil(function()
    return pred() or hs.timer.secondsSinceEpoch() > deadline
  end, function() fn(pred()) end, POLL)
end

local function key(mods, k)
  hs.eventtap.keyStroke(mods, k, KEY_DELAY_US)
end

local function readFile(path)
  local f = io.open(path)
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

local function writeFile(path, s)
  local f = assert(io.open(path, "w"))
  f:write(s)
  f:close()
end

local function parseEnv(s)
  local env, pos = {}, 1
  while pos <= #s do
    local stop = s:find("\0", pos, true) or #s + 1
    local entry = s:sub(pos, stop - 1)
    local eq = entry:find("=", 1, true)
    if eq then env[entry:sub(1, eq - 1)] = entry:sub(eq + 1) end
    pos = stop + 1
  end
  return env
end

local function editorFrame(screen)
  local f = screen:frame()
  local cols = math.floor((f.w * SIZE - 2 * PAD) / CELL_W)
  local lines = math.floor((f.h * SIZE - TITLE_H - 2 * PAD) / CELL_H)
  local w, h = cols * CELL_W + 2 * PAD, lines * CELL_H + 2 * PAD + TITLE_H
  local frame = hs.geometry.rect(math.floor(f.x + (f.w - w) / 2), math.floor(f.y + (f.h - h) / 2), w, h)
  return frame, cols, lines
end

local function restore(saved)
  -- Password managers clear concealed data later, but only while they still own the pasteboard.
  if not saved[CONCEALED] then hs.pasteboard.writeAllData(saved) end
end

local function pasteInto(win, text)
  win:focus()
  waitFor(function()
    local w = hs.window.focusedWindow()
    return w and w:id() == win:id()
  end, 1, function(focused)
    if not focused then
      hs.pasteboard.setContents(text)
      hs.alert.show("Edited text is in the clipboard")
      return
    end
    local saved = hs.pasteboard.readAllData()
    hs.pasteboard.writeAllData({ [TEXT] = text, [TRANSIENT] = "" })
    local count = hs.pasteboard.changeCount()
    key({ "cmd" }, "a")
    key({ "cmd" }, "v")
    -- The app reads the pasteboard only when it handles cmd+v, so an early restore pastes the old content.
    restoreTimer = hs.timer.doAfter(RESTORE_DELAY, function()
      if hs.pasteboard.changeCount() == count then restore(saved) end
    end)
  end)
end

local function openInNvim(text, screen, onDone)
  local dir = hs.fs.temporaryDirectory():gsub("/$", "")
  local path = ("%s/edit-%s.md"):format(dir, hs.host.uuid())
  writeFile(path, text)

  local frame, cols, lines = editorFrame(screen)
  local mode = screen:currentMode()
  local scale = mode and mode.scale or 1
  local sh, flag = "/bin/sh", "-c"
  if not loginEnv then sh, flag = SHELL, "-lc" end

  local task = hs.task.new(ALACRITTY, function()
    local new = readFile(path) -- nil after :cq
    os.remove(path)
    if new then onDone(new) end
  end, {
    "-o", 'window.startup_mode="Windowed"',
    "-o", "window.dimensions.columns=" .. cols,
    "-o", "window.dimensions.lines=" .. lines,
    "-o", "window.position.x=" .. math.floor(frame.x * scale),
    "-o", "window.position.y=" .. math.floor((frame.y + TITLE_H) * scale),
    "-e", sh, flag, 'nvim "$1" || rm -f "$1"', "nvim", path,
  })
  local env = loginEnv or task:environment()
  -- An inherited TMPDIR can point to a deleted directory, and Alacritty creates its IPC socket there.
  env.TMPDIR = hs.fs.temporaryDirectory()
  task:setEnvironment(env)
  task:start()

  waitFor(function()
    local app = hs.application.applicationForPID(task:pid())
    -- mainWindow() can be nil while the new instance is not active.
    return app and (app:mainWindow() or app:allWindows()[1])
  end, 3, function(w)
    if w then w:setFrame(frame, 0):focus() end
  end)
end

local function editInNvim()
  local win = hs.window.focusedWindow()
  if not win then return end
  local screen = win:screen() or hs.screen.mainScreen()

  local saved = hs.pasteboard.readAllData()
  local count = hs.pasteboard.changeCount()
  key({ "cmd" }, "a")
  key({ "cmd" }, "c")

  waitFor(function() return hs.pasteboard.changeCount() ~= count end, 0.3, function(copied)
    local text = copied and hs.pasteboard.getContents() or ""
    if copied then restore(saved) end
    openInNvim(text, screen, function(new)
      if not text:find("\n$") then new = new:gsub("\n$", "") end
      if new ~= text then pasteInto(win, new) end
    end)
  end)
end

hs.task.new(SHELL, function(code, out)
  if code == 0 then loginEnv = parseEnv(out) end
end, { "-lc", "env -0" }):start()

hs.hotkey.bind({ "cmd" }, "'", function()
  -- Cmd can stay down, but a held ctrl or alt would change the synthetic Cmd+A/C.
  waitFor(function()
    local m = hs.eventtap.checkKeyboardModifiers()
    return not (m.alt or m.ctrl or m.shift)
  end, 2, editInNvim)
end)
