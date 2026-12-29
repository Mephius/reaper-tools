-- @noindex
-- Mock-REAPER test harness for rig_scenes_engine.lua
local ENGINE = arg[1]

local fails, passes = 0, 0
local function check(cond, msg)
  if cond then passes = passes + 1 else fails = fails + 1; print("FAIL: " .. msg) end
end

---------------------------------------------------------------------------
-- mock world
local gmem, ext, clock = {}, {}, 1000
local log = {}            -- call order log for set operations
local prevent = 0
local deferred, atexit_fn
local console = {}
local global_override = -1
local cc = 1
local throw_on_get = false
local dialog_answer = { true, "" }

local guid_n = 0
local function newguid() guid_n = guid_n + 1; return ("{%08d-0000-0000-0000-000000000000}"):format(guid_n) end

local function mkfx(ident, nparams, enabled)
  local fx = { ident = ident, guid = newguid(), enabled = enabled ~= false, offline = false, params = {} }
  -- last three are REAPER pseudo params bypass / wet / delta
  for i = 1, nparams do fx.params[i] = 0.5 end
  fx.n = nparams + 3
  fx.params[nparams + 1] = 0; fx.params[nparams + 2] = 1; fx.params[nparams + 3] = 0
  return fx
end
local function mktrack(depth_change, fxs)
  return { guid = newguid(), mute = 0, vol = 1, fdepth = depth_change, fx = fxs or {}, automode = 0, valid = true }
end

local proj = { tracks = {} }
local P = setmetatable({}, { __tostring = function() return "proj" end })

local function track_depth(idx)
  local d = 0
  for i = 1, idx - 1 do d = d + proj.tracks[i].fdepth end
  return d
end
local function idx_of(tr) for i, t in ipairs(proj.tracks) do if t == tr then return i end end end

-- track extension data ("P_EXT:...") lives in tr.pext; undo restores it
undo_stack, undo_open = {}, nil
redo_desc = nil -- what REAPER could redo (nil = nothing)
function snapshot_pext()
  local s = {}
  for _, tr in ipairs(proj.tracks) do
    local c = {}
    for k, v in pairs(tr.pext or {}) do c[k] = v end
    s[tr] = c
  end
  return s
end
function undo_last()
  local u = table.remove(undo_stack)
  for tr, c in pairs(u.before) do tr.pext = c end
  return u
end
function stored(tr, name) return tr.pext and tr.pext["P_EXT:RigScenes_" .. name] end

MASTER = { name = "master", guid = "{MASTER}", fx = {}, mute = 0, vol = 1, fdepth = 0, automode = 0 }
chunk_reads = 0

reaper = {
  gmem_attach = function() end,
  gmem_read = function(i) return gmem[i] or 0 end,
  gmem_write = function(i, v) assert(type(v) == "number", "number expected"); gmem[i] = v end,
  time_precise = function() return clock end,
  EnumProjects = function() return P, proj.fn or "" end,
  GetProjectStateChangeCount = function() return cc end,
  CountTracks = function() return #proj.tracks end,
  GetTrack = function(_, i) return proj.tracks[i + 1] end,
  ValidatePtr2 = function(_, tr) return tr.valid and idx_of(tr) ~= nil end,
  GetTrackDepth = function(tr) return track_depth(idx_of(tr)) end,
  GetTrackGUID = function(tr) return tr.guid end,
  GetMediaTrackInfo_Value = function(tr, k)
    if k == "B_MUTE" then return tr.mute elseif k == "D_VOL" then return tr.vol
    elseif k == "I_AUTOMODE" then return tr.automode elseif k == "IP_TRACKNUMBER" then return idx_of(tr) end
  end,
  SetMediaTrackInfo_Value = function(tr, k, v)
    log[#log + 1] = ("%s %s=%s prevent=%d"):format(tr.name or "?", k, v, prevent)
    if k == "B_MUTE" then tr.mute = v elseif k == "D_VOL" then tr.vol = v end
  end,
  TrackFX_GetCount = function(tr) return #tr.fx end,
  TrackFX_GetNamedConfigParm = function(tr, f, k)
    local fx = f >= 0x1000000 and tr.rec[f - 0x1000000 + 1] or tr.fx[f + 1]
    if k == "fx_ident" then return true, fx.ident end
    return false, ""
  end,
  TrackFX_GetFXGUID = function(tr, f)
    if f >= 0x1000000 then return tr.rec[f - 0x1000000 + 1].guid end
    return tr.fx[f + 1].guid
  end,
  TrackFX_GetRecCount = function(tr) return tr.rec and #tr.rec or 0 end,
  GetMasterTrack = function() return MASTER end,
  GetTrackStateChunk = function(tr)
    chunk_reads = chunk_reads + 1
    local t = { "<TRACK" }
    for _, fx in ipairs(tr.fx) do t[#t + 1] = "<FX " .. fx.ident .. "\nFXID " .. fx.guid end
    for _, fx in ipairs(tr.rec or {}) do t[#t + 1] = "<FX " .. fx.ident .. "\nFXID " .. fx.guid end
    if tr.state_extra then t[#t + 1] = tr.state_extra end
    t[#t + 1] = ">"
    return true, table.concat(t, "\n")
  end,
  EnumProjExtState = function(_, sec, i)
    local keys = {}
    for k in pairs(ext) do keys[#keys + 1] = k end
    table.sort(keys)
    local k = keys[i + 1]
    if not k then return false, "", "" end
    return true, k, ext[k]:sub(1, 4095)
  end,
  TrackFX_GetOffline = function(tr, f) return tr.fx[f + 1].offline end,
  TrackFX_GetParam = function(tr, f, p) local v = tr.fx[f + 1].params[p + 1]; return v, 0, 7 end,
  TrackFX_GetNumParams = function(tr, f) return tr.fx[f + 1].n end,
  TrackFX_SetParam = function(tr, f, p, v) tr.fx[f + 1].params[p + 1] = v end,
  TrackFX_GetParamNormalized = function(tr, f, p)
    if throw_on_get then throw_on_get = false; error("boom") end
    return tr.fx[f + 1].params[p + 1]
  end,
  TrackFX_SetParamNormalized = function(tr, f, p, v)
    log[#log + 1] = ("%s fx%d p%d=%s"):format(tr.name or "?", f, p, v)
    tr.fx[f + 1].params[p + 1] = v
  end,
  TrackFX_GetEnabled = function(tr, f) return tr.fx[f + 1].enabled end,
  TrackFX_SetEnabled = function(tr, f, e) log[#log + 1] = ("%s fx%d enabled=%s"):format(tr.name or "?", f, tostring(e)); tr.fx[f + 1].enabled = e end,
  TrackFX_GetParamFromIdent = function(tr, f, id)
    local n = tr.fx[f + 1].n
    if id == ":bypass" then return n - 3 elseif id == ":wet" then return n - 2 elseif id == ":delta" then return n - 1 end
    return -1
  end,
  GetGlobalAutomationOverride = function() return global_override end,
  GetProjExtState = function(_, sec, key) local v = ext[key:upper()]; return v and 1 or 0, v or "" end,
  SetProjExtState = function(_, sec, key, v) if v == "" then ext[key:upper()] = nil else ext[key:upper()] = v end; return 1 end,
  MarkProjectDirty = function() end,
  GetSetMediaTrackInfo_String = function(tr, key, v, set)
    tr.pext = tr.pext or {}
    if set then
      if v == "" then tr.pext[key] = nil else tr.pext[key] = v end
      return true, v
    end
    local x = tr.pext[key]
    return x ~= nil, x or ""
  end,
  Undo_BeginBlock2 = function() undo_open = snapshot_pext() end,
  Undo_CanRedo2 = function() return redo_desc end,
  Undo_CanUndo2 = function() return undo_stack[#undo_stack] and undo_stack[#undo_stack].label end,
  Undo_EndBlock2 = function(_, label, flags)
    undo_stack[#undo_stack + 1] = { label = label, flags = flags, before = undo_open }
    undo_open = nil
  end,
  PreventUIRefresh = function(d) prevent = prevent + d end,
  GetUserInputs = function(title, n, caps, def) return dialog_answer[1], dialog_answer[2] end,
  ShowConsoleMsg = function(s) console[#console + 1] = s end,
  set_action_options = function() end,
  atexit = function(f) atexit_fn = f end,
  defer = function(f) deferred = f end,
}

-- rig: folder parent with controller + delay, child amp, child EQ, then an unrelated track
local ctrl = mkfx("RigScenes/rig_scenes.jsfx", 3); ctrl.params[1] = 0; ctrl.params[2] = 0; ctrl.params[3] = 0
local function B() return 1000 + ctrl.params[2] * 512 end
local function K(n) return (ctrl.guid:gsub("[{}]", "") .. "_" .. n):upper() end
local rig = mktrack(1, { ctrl, mkfx("Deelay.component", 5, false) }); rig.name = "rig"
local amp = mktrack(0, { mkfx("Ampbox.component", 10) }); amp.name = "amp"
local eq  = mktrack(-1, { mkfx("ProQ.component", 8) }); eq.name = "eq"
local other = mktrack(0, { mkfx("Other.component", 3) }); other.name = "other"
proj.tracks = { rig, amp, eq, other }

local function step(n) for _ = 1, n or 1 do clock = clock + 0.034; local f = deferred; deferred = nil; if f then f() end end end
local function set_scene(s) ctrl.params[1] = s end
local function req(op, s, name)
  gmem[1] = s; gmem[4] = op; gmem[5] = ctrl.params[2]; gmem[7] = ctrl.params[3]
  if name then for k = 1, #name do gmem[50 + k - 1] = name:byte(k) end; gmem[50 + #name] = 0 end
  gmem[0] = (gmem[0] or 0) + 1
  step()
  check(gmem[3] == gmem[0], "request acked (op " .. op .. ")")
  return gmem[8]
end
local function name_of(s)
  local t = {}
  for k = 0, 31 do local c = gmem[B() + 100 + s * 32 + k] or 0; if c <= 0 then break end; t[#t + 1] = string.char(c) end
  return table.concat(t)
end

---------------------------------------------------------------------------
dofile(ENGINE)
step(3)
check(gmem[B() + 1] == 1, "attached, status OK (got " .. tostring(gmem[B() + 1]) .. ")")
check(prevent == 0, "PreventUIRefresh balanced")

-- save scene 0
amp.fx[1].params[1] = 0.1
check(req(1, 0) == 1, "save scene 0 ok")
check(gmem[B() + 10] == 1, "scene 0 has data")
check(stored(rig, "scene0"):find("rig_scenes") == nil, "controller not captured")
check(select(2, stored(rig, "scene0"):gsub("\nF ", "")) + (stored(rig, "scene0"):sub(1,2) == "F " and 1 or 0) == 3, "3 FX captured (not controller, not other track)")
check(stored(rig, "scene0"):find(other.guid, 1, true) == nil, "track outside folder not captured")

-- scene 1: different sound, eq track muted, delay on, quieter amp
amp.fx[1].params[1] = 0.9; eq.mute = 1; rig.fx[2].enabled = true; amp.vol = 0.5
set_scene(1); step()
check(req(1, 1) == 1, "save scene 1 ok")

-- switch to 0: verify restore + order
log = {}
set_scene(0); step()
check(math.abs(amp.fx[1].params[1] - 0.1) < 1e-9, "scene 0 param restored")
check(eq.mute == 0 and amp.vol == 1 and rig.fx[2].enabled == false, "scene 0 mute/vol/enable restored")
local pos = {}
for i, l in ipairs(log) do
  if l:find("enabled=false") then pos.disable = i end
  if l:find("p0=") then pos.param = pos.param or i end
  if l:find("B_MUTE=0") then pos.unmute = i end
  if l:find("D_VOL=1") then pos.volup = i end
end
check(pos.disable and pos.param and pos.disable < pos.param, "FX disabled before params")
check(pos.unmute and pos.unmute > pos.param, "unmute after params")
check(pos.volup and pos.volup > pos.param, "volume raise after params")
check(#log <= 6, "only changed values written (" .. #log .. " writes)")
check(prevent == 0, "PreventUIRefresh balanced after recall")
check(gmem[B() + 20] == 0 and gmem[B() + 21] == 0 and gmem[B() + 22] == 0 and gmem[B() + 23] == 0, "clean recall report")

-- switch back to same scene: no writes
log = {}; step(3)
check(#log == 0, "idle cycles write nothing")

-- param count change on amp -> changed=1, no param writes to it, enabled still applied
amp.fx[1].n = amp.fx[1].n + 1; amp.fx[1].params[amp.fx[1].n] = 0
amp.fx[1].enabled = false
log = {}
set_scene(1); step()
check(gmem[B() + 23] == 1, "changed plugin reported")
local wrote_amp_param = false
for _, l in ipairs(log) do if l:find("^amp fx0 p") then wrote_amp_param = true end end
check(not wrote_amp_param, "no params written to changed plugin")
check(amp.fx[1].enabled == true, "on/off still restored on changed plugin")
amp.fx[1].n = amp.fx[1].n - 1

-- remove eq FX, add new FX on amp -> gone 1, new 1
local eqfx = table.remove(eq.fx, 1)
table.insert(amp.fx, mkfx("New.component", 2))
set_scene(0); step()
check(gmem[B() + 21] == 1, "gone reported (" .. tostring(gmem[B() + 21]) .. ")")
check(gmem[B() + 22] == 1, "new reported (" .. tostring(gmem[B() + 22]) .. ")")
check(gmem[B() + 20] == 0, "report is for scene 0")
-- saving the current scene clears the report
check(req(1, 0) == 1, "re-save ok")
check(gmem[B() + 21] == 0 and gmem[B() + 22] == 0, "report cleared after re-save")
eq.fx[1] = eqfx; table.remove(amp.fx, 2)

-- rename: '|' sanitized, no-op detection, empty = default
dialog_answer = { true, "  Lead|Solo  " }
check(req(3, 1, "Lead") == 1, "rename ok")
check(name_of(1) == "Lead/Solo", "name sanitized (got '" .. name_of(1) .. "')")
check(gmem[6] == 0, "busy cleared after dialog")
dialog_answer = { true, "Lead/Solo" }
check(req(3, 1, "Lead/Solo") == 0, "unchanged rename is a no-op")
dialog_answer = { true, "Rhythm" }
check(req(3, 0, "Rhythm") == 0, "keeping default name stores nothing")
check(stored(rig, "name0") == nil, "no name stored for default")
dialog_answer = { false, "" }
check(req(3, 0, "Rhythm") == 0, "cancelled rename")
dialog_answer = { true, ("é"):rep(40) }
check(req(3, 2, "Crunch") == 1, "long utf-8 rename ok")
check(#name_of(2) <= 31 and utf8.len(name_of(2)) ~= nil, "long name clipped on a utf-8 boundary")
dialog_answer = { true, "" }
check(req(3, 2, name_of(2)) == 1, "empty name resets to default")
check(stored(rig, "name2") == nil and name_of(2) == "", "custom name removed")

-- clear
check(req(2, 1) == 1, "clear ok")
check(gmem[B() + 11] == 0, "scene 1 empty after clear")
check(req(1, 16) == -1, "bad target rejected")
check(req(7, 0) == -1, "bad op rejected")

-- switching to an empty scene changes nothing
log = {}
set_scene(1); step()
check(#log == 0, "empty scene recall writes nothing")

-- automation write mode pauses recall, applies afterwards
set_scene(0); step()
amp.fx[1].params[1] = 0.77
check(req(1, 2) == 1, "save into another scene ok")
amp.fx[1].params[1] = 0.1
amp.automode = 4
step()
check(req(1, 3) == 1, "save while paused ok")
set_scene(2); step()
check(gmem[B() + 1] == 3, "status paused in latch")
check(math.abs(amp.fx[1].params[1] - 0.1) < 1e-9, "no recall while paused")
amp.automode = 1
step()
check(gmem[B() + 1] == 1, "status ok again")
check(math.abs(amp.fx[1].params[1] - 0.77) < 1e-9, "pending recall applied after pause")
set_scene(0); step()
global_override = 3; step(); check(gmem[B() + 1] == 3, "global write override pauses")
global_override = 1; amp.automode = 4; step(); check(gmem[B() + 1] == 1, "global read override wins over track latch")
global_override = -1; amp.automode = 0; step()

-- second instance -> MULTI, requests rejected
local ctrl2 = mkfx("RigScenes/rig_scenes.jsfx", 3); ctrl2.params[2] = 0; ctrl2.params[3] = 0
table.insert(amp.fx, ctrl2); cc = cc + 1
clock = clock + 1; step(2)
check(gmem[B() + 1] == 2, "nested instance -> both nested")
check(req(1, 0) == -1, "request rejected while nested")
table.remove(amp.fx); cc = cc + 1; clock = clock + 1; step(2)
check(gmem[B() + 1] == 1, "back to ok after removing nested instance")

-- controller moved within chain -> reattach, no recall
table.remove(rig.fx, 1); table.insert(rig.fx, ctrl); cc = cc + 1
log = {}
step(5)
check(gmem[B() + 1] == 1, "reattached after move")
check(#log == 0, "move does not trigger recall")

-- controller offline -> detached
ctrl.offline = true; step(); check(gmem[B() + 1] == 0, "offline controller -> detached")
ctrl.offline = false; step(); check(gmem[B() + 1] == 1, "online again")

-- controller removed -> detached, request answered -1
local removed = table.remove(rig.fx)
step(5)
check(gmem[B() + 1] == 0, "removed controller -> detached")
check(req(1, 0) == -1, "request rejected while detached")
table.insert(rig.fx, removed); cc = cc + 1; clock = clock + 1; step(2)
check(gmem[B() + 1] == 1, "re-added -> attached")

-- slider moved while engine "off" (simulate: new project file name -> re-adopt)
set_scene(0); step()
amp.fx[1].params[1] = 0.33   -- current sound differs
rig.pext["P_EXT:RigScenes_active"] = "1"              -- last applied was scene 1 ...
proj.fn = "/tmp/other.rpp"     -- ... project switch forces re-attach
step(3)
check(math.abs(amp.fx[1].params[1] - 0.1) < 1e-9, "re-attach catches up a slider moved while off")
-- and adopts without touching sound when consistent
amp.fx[1].params[1] = 0.44
proj.fn = "/tmp/third.rpp"; step(3)
check(math.abs(amp.fx[1].params[1] - 0.44) < 1e-9, "re-attach adopts current sound when scene unchanged")

-- save, clear and rename are undo points; an undo shows in the plugin
local function after_undo() undo_last(); cc = cc + 1; clock = clock + 1; step(2) end
local n_undo = #undo_stack
check(req(1, 5) == 1, "save scene 6")
check(#undo_stack == n_undo + 1 and undo_stack[#undo_stack].label == "Rig Scenes: save scene 6", "save is an undo point")
check(undo_stack[#undo_stack].flags == 1, "undo point covers track data")
check(gmem[B() + 15] == 1, "scene 6 shown as saved")
after_undo()
check(stored(rig, "scene5") == nil and gmem[B() + 15] == 0, "undo of save shows in the plugin")
dialog_answer = { true, "Verse" }
check(req(3, 4, "Ambient") == 1, "rename")
check(undo_stack[#undo_stack].label == 'Rig Scenes: rename scene 5 to "Verse"', "rename undo label")
check(name_of(4) == "Verse", "renamed")
after_undo()
check(name_of(4) == "", "undo of rename shows in the plugin")
check(req(2, 0) == 1, "clear")
check(undo_stack[#undo_stack].label:find("^Rig Scenes: clear scene 1") ~= nil, "clear undo label")
check(gmem[B() + 10] == 0, "cleared")
after_undo()
check(gmem[B() + 10] == 1, "undo of clear shows in the plugin")
local n2 = #undo_stack
check(req(2, 6) == 0 and #undo_stack == n2, "clearing an empty scene: nothing changed, no undo point")
dialog_answer = { false, "" }
check(req(3, 1, "x") == 0 and #undo_stack == n2, "cancelled rename: no undo point")
check(prevent == 0, "PreventUIRefresh balanced")

-- a scene switch is one undo point, made only when something changes
local delay
for _, x in ipairs(rig.fx) do if x ~= ctrl then delay = x end end
amp.fx[1].params[1] = 0.77; delay.enabled = false
check(req(1, 1) == 1, "save scene 2")
amp.fx[1].params[1] = 0.44
local n3 = #undo_stack
set_scene(1); step()
check(math.abs(amp.fx[1].params[1] - 0.77) < 1e-9, "scene 2 recalled")
check(#undo_stack == n3 + 1 and undo_stack[#undo_stack].label == 'Rig Scenes: recall scene 2 "Lead/Solo"',
  "recall is one named undo point")
check(undo_stack[#undo_stack].flags == 3, "covering FX and track state")
check(undo_open == nil, "undo point closed")
check(req(1, 6) == 1, "save the current sound as scene 7")
local n4 = #undo_stack
set_scene(6); step()
check(#undo_stack == n4 + 1 and undo_stack[#undo_stack].label:find("^Rig Scenes: recall scene 7") ~= nil,
  "switch to a scene that sounds the same: still one undo point (keeps slider and active scene together)")
n4 = #undo_stack
check(stored(rig, "active") == "6", "active scene still noted")
step(3)
check(#undo_stack == n4, "no undo point while the scene stays")

-- undo of a scene switch puts back the slider and the stored active scene
-- together, along with any tweak made after the earlier recall: the engine
-- keeps that sound and adds nothing to the undo history
set_scene(1); step()                        -- recall scene 2 (sound of scene 2)
amp.fx[1].params[1] = 0.66                  -- a tweak, its own undo point in REAPER
set_scene(0); step()                        -- recall scene 1: one undo point
check(undo_stack[#undo_stack].label:find("^Rig Scenes: recall scene 1") ~= nil, "switch to scene 1 recorded")
local n5 = #undo_stack
undo_last()                                 -- REAPER restores the track data...
set_scene(1); amp.fx[1].params[1] = 0.66    -- ...the slider and the tweaked FX
cc = cc + 1; clock = clock + 1; step(2)
check(math.abs(amp.fx[1].params[1] - 0.66) < 1e-9, "undo keeps the tweak made after the recall")
check(#undo_stack == n5 - 1, "undo navigation adds no undo point")
check(stored(rig, "active") == "1", "active scene as undo restored it")
-- a click on the scene that is on does nothing; a click on another recalls
set_scene(0); step()
check(math.abs(amp.fx[1].params[1] - 0.66) > 1e-9, "click on another scene recalls it")
check(#undo_stack == n5 and undo_stack[#undo_stack].label:find("^Rig Scenes: recall scene 1") ~= nil, "as one undo point")

---------------------------------------------------------------------------
-- footswitches: "Go to scene N" parameters (3..10)
do
  local go = mkfx("RigScenes/rig_scenes.jsfx", 11)
  for p = 4, 11 do go.params[p] = 0 end
  -- an older JSFX has REAPER's bypass/wet/delta where the first ones would be
  local before = #undo_stack
  local old_scene = ctrl.params[1]
  ctrl.params[5] = 0; step(); ctrl.params[5] = 1; step(2)
  check(ctrl.params[1] == old_scene and #undo_stack == before, "wet of an older JSFX is not a footswitch")

  -- update the plugin in place, one pressed parameter already in the project
  ctrl.n = go.n
  for p = 4, go.n do ctrl.params[p] = go.params[p] end
  ctrl.params[5] = 1
  step(3)
  check(ctrl.params[1] == old_scene and #undo_stack == before, "a parameter that is already 1 is not a press")
  ctrl.params[5] = 0; step()

  local function press(n) ctrl.params[3 + n] = 1 end
  local function release_btn(n) ctrl.params[3 + n] = 0 end
  set_scene(0); step()
  local u = #undo_stack
  press(2); step()
  check(ctrl.params[1] == 1 and stored(rig, "active") == "1", "press switches to its scene")
  check(#undo_stack == u + 1 and undo_stack[#undo_stack].label:find("recall scene 2", 1, true) ~= nil, "a press is one undo point")
  check(ctrl.params[5] == 0, "the pressed parameter is put back to 0")
  release_btn(2); step(2)
  check(ctrl.params[1] == 1 and #undo_stack == u + 1, "release does nothing (used to go to scene 1)")
  press(2); step(); release_btn(2); step()
  check(#undo_stack == u + 1, "pressing the active scene's button does nothing")

  -- a tap shorter than an engine cycle: only the JSFX saw it
  gmem[B() + 26] = 0; gmem[B() + 25] = (gmem[B() + 25] or 0) + 1
  step()
  check(ctrl.params[1] == 0 and stored(rig, "active") == "0", "latched tap switches")
  step(3)
  check(#undo_stack == u + 2, "a latched tap counts once")

  -- paused: kept, last press wins, dropped when the Scene slider moves
  amp.automode = 4; step()
  press(3); step(); release_btn(3); press(2); step(); release_btn(2); step()
  check(ctrl.params[1] == 0, "a press while paused doesn't write the slider")
  amp.automode = 0; step()
  check(ctrl.params[1] == 1, "the last press is applied after the pause")
  amp.automode = 4; step()
  press(3); step(); release_btn(3); step()
  set_scene(0); step()
  amp.automode = 0; step(2)
  check(ctrl.params[1] == 0, "a scene picked later wins over an earlier press")

  -- MIDI learn request
  local at
  for f, fx in ipairs(rig.fx) do if fx == ctrl then at = f - 1 end end
  local touched, ran = { true, 1, at, 4 }, {}
  reaper.GetLastTouchedFX = function() return table.unpack(touched) end
  reaper.Main_OnCommand = function(id) ran[#ran + 1] = id; check(gmem[6] == 1, "busy while the learn window is open") end
  check(req(4, 1) == 0 and #ran == 1 and ran[1] == 41144, "learn opens for the touched parameter")
  check(gmem[6] == 0, "busy cleared after learn")
  touched = { true, 2, 0, 7 }
  local function ask(s)
    gmem[1] = s; gmem[4] = 4; gmem[5] = ctrl.params[2]; gmem[7] = ctrl.params[3]
    gmem[0] = gmem[0] + 1
  end
  ask(1); step()
  check(gmem[3] ~= gmem[0] and #ran == 1, "waits while another parameter was touched last")
  touched = { true, 1, at, 4 }; step()
  check(gmem[3] == gmem[0] and gmem[8] == 0 and #ran == 2, "opens once the touch arrives")
  touched = { false }
  ask(1); step(20)
  check(gmem[3] == gmem[0] and gmem[8] == -1 and #ran == 2, "never opens for another parameter")
  -- a request rejected while waiting doesn't shorten the next one's wait
  ask(1); step(); amp.automode = 4; step()
  check(gmem[8] == -1 and gmem[3] == gmem[0], "learn rejected while paused")
  amp.automode = 0; step(20)
  ask(1); step()
  check(gmem[3] ~= gmem[0], "the next learn request waits again")
  -- an error while a request waits must not stop the engine
  local get = reaper.GetProjectStateChangeCount
  reaper.GetProjectStateChangeCount = function() error("boom") end
  step()
  reaper.GetProjectStateChangeCount = get
  check(deferred ~= nil and gmem[3] == gmem[0], "error while learn waits: loop goes on, request answered")
  clock = clock + 6; step(2); console = {}

  -- a soft pad hit
  set_scene(0); step()
  ctrl.params[5] = 0.1; step()
  check(ctrl.params[1] == 1, "a low value is a press")
  -- undo that restores a pressed parameter is not a press, a press after it is
  set_scene(0); step()
  local n = #undo_stack
  redo_desc = "Edit FX parameter"; ctrl.params[5] = 1; step()
  gmem[B() + 26] = 1; gmem[B() + 25] = gmem[B() + 25] + 1; step()
  check(ctrl.params[1] == 0 and #undo_stack == n, "undo restoring a pressed parameter doesn't switch")
  ctrl.params[5] = 0; clock = clock + 1; step()
  ctrl.params[5] = 1; step()
  check(ctrl.params[1] == 1, "a press after an undo works")
  redo_desc = nil; step()

  -- reverting to a project saved with a pressed parameter (new track pointers)
  set_scene(0); step(); clock = clock + 1; step()
  local reloaded = {}
  for k, v in pairs(rig) do reloaded[k] = v end
  proj.tracks[1] = reloaded; ctrl.params[5] = 1; cc = cc + 1
  clock = clock + 1; step(3)
  check(gmem[B() + 1] == 1 and ctrl.params[1] == 0, "a pressed parameter in a reverted project is not a press")
  ctrl.params[5] = 0; proj.tracks[1] = rig; cc = cc + 1; clock = clock + 1; step(3)
end
set_scene(0); step()

---------------------------------------------------------------------------
-- 16 scenes: 9-16 have their flags and names in a second gmem block
do
  local function M() return 40000 + ctrl.params[2] * 512 end
  local function name_hi(s)
    local t = {}
    for k = 0, 31 do local c = gmem[M() + 100 + (s - 8) * 32 + k] or 0; if c <= 0 then break end; t[#t + 1] = string.char(c) end
    return table.concat(t)
  end
  check(gmem[10] == 16, "engine tells how many scenes it handles")

  -- the plugin of 1.1.0, not reloaded after the update: 8 footswitches
  check(ctrl.n == 14, "still the 1.1.0 plugin")
  local before, old_scene = #undo_stack, ctrl.params[1]
  ctrl.params[13] = 0; step(); ctrl.params[13] = 1; step(2)
  check(ctrl.params[1] == old_scene and #undo_stack == before, "wet of the 1.1.0 plugin is not a footswitch")
  check(req(4, 8) == -1, "no MIDI learn for a parameter the 1.1.0 plugin lacks")
  ctrl.params[6] = 1; step(); ctrl.params[6] = 0; step()
  check(ctrl.params[1] == 2, "footswitch 3 of the 1.1.0 plugin works")
  set_scene(0); step()

  -- the 1.2.0 plugin: 3 + 16 "Go to scene" + scenes shown, and REAPER's 3
  ctrl.n = 23
  for p = 4, 19 do ctrl.params[p] = 0 end
  ctrl.params[20] = 8; ctrl.params[21] = 0; ctrl.params[22] = 1; ctrl.params[23] = 0
  step(3)
  check(ctrl.params[1] == 0 and gmem[B() + 1] == 1, "updated plugin is attached, no scene change")

  local names_lo = {}
  for s = 0, 7 do names_lo[s] = name_of(s) end
  amp.fx[1].params[1] = 0.21
  check(req(1, 15) == 1 and stored(rig, "scene15") ~= nil, "save scene 16")
  check(gmem[M() + 10 + 7] == 1 and gmem[M() + 10 + 6] == 0, "scene 16 shown as saved, 15 not")
  dialog_answer = { true, "Solo High" }
  check(req(3, 15, "Scene 16") == 1 and name_hi(15) == "Solo High", "rename scene 16")
  local same = true
  for s = 0, 7 do same = same and names_lo[s] == name_of(s) end
  check(same, "names of scenes 1-8 untouched")
  check(req(3, 8, "Scene 9") == 1 and name_hi(8) == "Solo High", "rename scene 9")

  amp.fx[1].params[1] = 0.77
  ctrl.params[3 + 16] = 1; step()
  check(ctrl.params[1] == 15 and math.abs(amp.fx[1].params[1] - 0.21) < 1e-9, "footswitch 16 recalls scene 16")
  check(ctrl.params[19] == 0 and ctrl.params[20] == 8, "button put back to 0, number of shown scenes left alone")
  gmem[B() + 26] = 8; gmem[B() + 25] = gmem[B() + 25] + 1; step()
  check(ctrl.params[1] == 8, "latched tap for scene 9")
  before = #undo_stack
  ctrl.params[20] = 16; step(2); ctrl.params[20] = 4; step(2)
  check(ctrl.params[1] == 8 and #undo_stack == before and stored(rig, "scene15") ~= nil,
    "changing the number of shown scenes switches and deletes nothing")
  set_scene(15); step()
  check(ctrl.params[1] == 15 and stored(rig, "active") == "15", "scene slider reaches scene 16")
  check(req(2, 15) == 1 and stored(rig, "scene15") == nil and gmem[M() + 17] == 0, "clear scene 16")
end
dialog_answer = { true, "" }
set_scene(0); step()

-- error inside a cycle: logged once, status error, loop keeps running, refresh
-- balanced, and the recall's undo point closed with what changed before it
delay.enabled = true -- scene 2 has the delay off: written before the failure
throw_on_get = true
set_scene(1); step()
check(undo_open == nil, "undo point closed after an error during recall")
check(undo_stack[#undo_stack].label == 'Rig Scenes: recall scene 2 "Lead/Solo"', "what changed before the error is one undo point")
check(#console == 1, "error logged once")
check(gmem[B() + 1] == 4, "status error")
check(prevent == 0, "PreventUIRefresh balanced after error")
check(deferred ~= nil, "loop still scheduled after error")
clock = clock + 6; step(2)
check(gmem[B() + 1] == 1, "status recovers after error window")

-- stopping the engine tells the plugins at once
step()
check(gmem[2] > 0, "heartbeat while running")
do
  local hb = gmem[2]
  local id = gmem[9]
  gmem[9] = 12345; atexit_fn()
  check(gmem[2] == hb, "an engine that was replaced leaves the new one's heartbeat alone")
  gmem[9] = id; atexit_fn()
  check(gmem[2] == 0, "heartbeat is 0 after the engine stops")
end

-- a newer engine takes over: this loop stops
gmem[9] = 12345
step()
check(deferred == nil, "old engine exits when a newer one starts")

print(("%d passed, %d failed"):format(passes, fails))
os.exit(fails == 0 and 0 or 1)
