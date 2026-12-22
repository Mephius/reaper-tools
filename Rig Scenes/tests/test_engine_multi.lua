-- @noindex
-- Mock-REAPER test harness for rig_scenes_engine.lua (multi-instance version)
local ENGINE = arg[1]

local fails, passes = 0, 0
local function check(cond, msg)
  if cond then passes = passes + 1 else fails = fails + 1; print("FAIL: " .. msg) end
end

---------------------------------------------------------------------------
-- mock world
local gmem, ext, clock = {}, {}, 1000
local log = {}
local prevent = 0
local deferred
local console = {}
local global_override = -1
local cc = 1
local throw_on_get = false
local dialog_answer = { true, "" }
local proj = { tracks = {} }
local P = {}

local guid_n = 0
local function newguid() guid_n = guid_n + 1; return ("{%08X-0000-4000-8000-000000000000}"):format(guid_n) end

local function mkfx(ident, nparams, enabled)
  local fx = { ident = ident, guid = newguid(), enabled = enabled ~= false, offline = false, params = {} }
  for i = 1, nparams do fx.params[i] = 0.5 end
  fx.n = nparams + 3
  fx.params[nparams + 1] = 0; fx.params[nparams + 2] = 1; fx.params[nparams + 3] = 0
  return fx
end
local function mkctrl(old_version)
  local c = mkfx("RigScenes/rig_scenes.jsfx", old_version and 1 or 3)
  c.params[1] = 0
  if not old_version then c.params[2] = 0; c.params[3] = 0 end
  return c
end
local function mktrack(name, depth_change, fxs)
  return { name = name, guid = newguid(), mute = 0, vol = 1, fdepth = depth_change, fx = fxs or {}, automode = 0 }
end

local function idx_of(tr) for i, t in ipairs(proj.tracks) do if t == tr then return i end end end
local function track_depth(idx) local d = 0; for i = 1, idx - 1 do d = d + proj.tracks[i].fdepth end; return d end

-- track extension data ("P_EXT:...") lives in tr.pext; undo restores it
undo_stack, undo_open = {}, nil
redo_desc = nil -- what REAPER could redo (nil = nothing)
scene_reads = 0 -- stored scenes read by the engine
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

-- FX by REAPER index: main chain, input FX (0x1000000 + n), or an FX inside a
-- container (indexes handed out by container_item.N, see cindex)
local cindex, cnext = {}, 0x2000000
local function fxat(tr, f)
  if f >= 0x2000000 then return cindex[f] end
  if f >= 0x1000000 then return tr.rec[f - 0x1000000 + 1] end
  return tr.fx[f + 1]
end
local function container_index(fx)
  if not fx.cidx then cnext = cnext + 1; fx.cidx = cnext; cindex[cnext] = fx end
  return fx.cidx
end

reaper = {
  gmem_attach = function() end,
  gmem_read = function(i) return gmem[i] or 0 end,
  gmem_write = function(i, v) gmem[i] = v end,
  time_precise = function() return clock end,
  EnumProjects = function() return P, proj.fn or "" end,
  GetProjectStateChangeCount = function() return cc end,
  CountTracks = function() return #proj.tracks end,
  GetTrack = function(_, i) return proj.tracks[i + 1] end,
  ValidatePtr2 = function(_, tr) return tr == MASTER or idx_of(tr) ~= nil end,
  GetTrackDepth = function(tr) return track_depth(idx_of(tr)) end,
  GetTrackGUID = function(tr) return tr.guid end,
  GetMediaTrackInfo_Value = function(tr, k)
    if k == "B_MUTE" then return tr.mute elseif k == "D_VOL" then return tr.vol
    elseif k == "I_AUTOMODE" then return tr.automode elseif k == "IP_TRACKNUMBER" then return idx_of(tr) end
  end,
  SetMediaTrackInfo_Value = function(tr, k, v)
    log[#log + 1] = ("%s %s=%s"):format(tr.name, k, v)
    if k == "B_MUTE" then tr.mute = v elseif k == "D_VOL" then tr.vol = v end
  end,
  TrackFX_GetCount = function(tr) return #tr.fx end,
  TrackFX_GetNamedConfigParm = function(tr, f, k)
    local fx = fxat(tr, f)
    if k == "fx_ident" then return true, fx.ident end
    if k == "container_count" and fx.children then return true, tostring(#fx.children) end
    local n = k:match("^container_item%.(%d+)$")
    if n and fx.children and fx.children[tonumber(n) + 1] then return true, tostring(container_index(fx.children[tonumber(n) + 1])) end
    return false, ""
  end,
  TrackFX_GetFXGUID = function(tr, f)
    local fx = fxat(tr, f)
    return fx and fx.guid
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
  TrackFX_GetOffline = function(tr, f) return fxat(tr, f).offline end,
  TrackFX_GetParam = function(tr, f, p) return fxat(tr, f).params[p + 1], 0, 1 end,
  TrackFX_SetParam = function(tr, f, p, v)
    log[#log + 1] = ("%s fx%d SETPARAM p%d=%s"):format(tr.name, f, p, v)
    fxat(tr, f).params[p + 1] = v
  end,
  TrackFX_GetNumParams = function(tr, f) return fxat(tr, f).n end,
  TrackFX_GetParamNormalized = function(tr, f, p)
    if throw_on_get then throw_on_get = false; error("boom") end
    return fxat(tr, f).params[p + 1]
  end,
  TrackFX_SetParamNormalized = function(tr, f, p, v)
    log[#log + 1] = ("%s fx%d p%d=%s"):format(tr.name, f, p, v)
    fxat(tr, f).params[p + 1] = v
  end,
  TrackFX_GetEnabled = function(tr, f) return fxat(tr, f).enabled end,
  TrackFX_SetEnabled = function(tr, f, e) log[#log + 1] = ("%s fx%d enabled=%s"):format(tr.name, f, tostring(e)); fxat(tr, f).enabled = e end,
  TrackFX_GetParamFromIdent = function(tr, f, id)
    local n = fxat(tr, f).n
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
    if key:find("RigScenes_scene", 1, true) then scene_reads = scene_reads + 1 end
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
  GetUserInputs = function() return dialog_answer[1], dialog_answer[2] end,
  ShowConsoleMsg = function(s) console[#console + 1] = s; if os.getenv("RS_DEBUG") then io.stderr:write(s) end end,
  set_action_options = function() end,
  atexit = function() end,
  defer = function(f) deferred = f end,
}

local function step(n) for _ = 1, n or 1 do clock = clock + 0.034; local f = deferred; deferred = nil; if f then f() end end end
local function settle() cc = cc + 1; clock = clock + 1; step(3) end

local function blk(c) return 1000 + c.params[2] * 512 end
local function status(c) return gmem[blk(c) + 1] end
local function owns(c) return c.params[2] >= 1 and c.params[3] > 0 and gmem[blk(c)] == c.params[3] end
local function has(c, s) return (gmem[blk(c) + 10 + s] or 0) > 0 end
local function rep(c) local b = blk(c); return gmem[b + 20], gmem[b + 21], gmem[b + 22], gmem[b + 23] end
local function name_of(c, s)
  local t, b = {}, blk(c) + 100 + s * 32
  for k = 0, 31 do local ch = gmem[b + k] or 0; if ch <= 0 then break end; t[#t + 1] = string.char(ch) end
  return table.concat(t)
end
local function req(c, op, s, name, slot, key)
  gmem[1] = s; gmem[4] = op; gmem[5] = slot or c.params[2]; gmem[7] = key or c.params[3]
  if name then for k = 1, #name do gmem[50 + k - 1] = name:byte(k) end; gmem[50 + #name] = 0 end
  gmem[0] = (gmem[0] or 0) + 1
  step()
  check(gmem[3] == gmem[0], "request acked")
  return gmem[8]
end
local function id(c) return c.guid:gsub("[{}]", "") end

---------------------------------------------------------------------------
-- project: rig A (folder: rigA > ampA, eqA), rig B (folder: rigB > cabB), loose track
local ctrlA = mkctrl()
local rigA = mktrack("rigA", 1, { ctrlA, mkfx("Deelay", 5, false) })
local ampA = mktrack("ampA", 0, { mkfx("Ampbox", 10) })
local eqA  = mktrack("eqA", -1, { mkfx("ProQ", 8) })
local ctrlB = mkctrl()
local rigB = mktrack("rigB", 1, { ctrlB })
local cabB = mktrack("cabB", -1, { mkfx("Cab", 4) })
local loose = mktrack("loose", 0, { mkfx("Other", 3) })
proj.tracks = { rigA, ampA, eqA, rigB, cabB, loose }

local function keys_on(tr)
  local n = 0
  for k in pairs(tr.pext or {}) do if k:find("^P_EXT:RigScenes_") then n = n + 1 end end
  return n
end
local function copy_pext(tr)
  local c = {}
  for k, v in pairs(tr.pext or {}) do c[k] = v end
  return c
end

-- stored by older versions in the project: unprefixed (one rig), captured on
-- rig A; keyed by FX GUID for rig B
ext.SCENE0 = ("T %s 0 1\nF %s 0 %s"):format(rigA.guid, rigA.fx[2].guid, "0.25,0.5,0.5,0.5,0.5,,1,")
ext.NAME1 = "Solo"
ext.ACTIVE = "0"
ext[(id(ctrlB) .. "_name3"):upper()] = "Bridge"

dofile(ENGINE)
step(3)

check(ctrlA.params[2] >= 1 and ctrlB.params[2] >= 1 and ctrlA.params[2] ~= ctrlB.params[2], "distinct slots assigned")
check(ctrlA.params[3] > 0 and ctrlB.params[3] > 0, "keys assigned")
check(owns(ctrlA) and owns(ctrlB), "both plugins own their blocks")
check(status(ctrlA) == 1 and status(ctrlB) == 1, "both rigs OK")
check(prevent == 0, "PreventUIRefresh balanced")

-- older storage moved onto the rigs' own tracks
check(ext.SCENE0 == nil and ext.NAME1 == nil and ext.ACTIVE == nil, "unprefixed keys removed from the project")
check(stored(rigA, "scene0") ~= nil, "old scene moved onto rig A's track")
check(stored(rigA, "scene0"):find("\nP " .. rigA.fx[2].guid .. " 1:1 Deelay", 1, true) ~= nil, "moved scene gets positions")
check(has(ctrlA, 0) and not has(ctrlB, 0), "moved scene shows on rig A only")
check(name_of(ctrlA, 1) == "Solo" and name_of(ctrlB, 1) == "", "moved name on rig A only")
check(ext[(id(ctrlB) .. "_name3"):upper()] == nil and name_of(ctrlB, 3) == "Bridge", "GUID-keyed name moved onto rig B's track")
check(stored(rigA, "v") == "1" and stored(rigB, "v") == "1", "both rig tracks marked")
check(keys_on(ampA) == 0 and keys_on(cabB) == 0 and keys_on(loose) == 0, "nothing stored on other tracks")

-- independent saves and recalls
ampA.fx[1].params[1] = 0.1
check(req(ctrlA, 1, 1) == 1, "save A scene 1")
cabB.fx[1].params[1] = 0.2
check(req(ctrlB, 1, 1) == 1, "save B scene 1")
check(has(ctrlA, 1) and has(ctrlB, 1), "both have scene 1")
check(not stored(rigA, "scene1"):find(cabB.guid, 1, true), "A's scene does not contain B's tracks")
check(not stored(rigA, "scene1"):find(loose.guid, 1, true), "A's scene does not contain loose track")
check(stored(rigB, "scene1") ~= nil and stored(cabB, "scene1") == nil, "B's scene stored on B's folder track")

ampA.fx[1].params[1] = 0.9; cabB.fx[1].params[1] = 0.8
check(req(ctrlA, 1, 2) == 1, "save A scene 2")
check(req(ctrlB, 1, 2) == 1, "save B scene 2")

ctrlA.params[1] = 1; step()
check(math.abs(ampA.fx[1].params[1] - 0.1) < 1e-9, "A recalls its scene 1")
check(math.abs(cabB.fx[1].params[1] - 0.8) < 1e-9, "B untouched by A's switch")
ctrlB.params[1] = 1; step()
check(math.abs(cabB.fx[1].params[1] - 0.2) < 1e-9, "B recalls its scene 1")
check(math.abs(ampA.fx[1].params[1] - 0.1) < 1e-9, "A untouched by B's switch")

-- rename routed to the right rig
dialog_answer = { true, "Djent|Chug" }
check(req(ctrlB, 3, 0, "Rhythm") == 1, "rename on B")
check(name_of(ctrlB, 0) == "Djent/Chug" and name_of(ctrlA, 0) == "", "rename only on B, sanitized")

-- wrong key / unknown slot rejected
check(req(ctrlA, 2, 1, nil, ctrlA.params[2], ctrlA.params[3] + 1) == -1, "wrong key rejected")
check(has(ctrlA, 1), "nothing cleared by a rejected request")
check(req(ctrlA, 2, 1, nil, 63, 5) == -1, "unknown slot rejected")

-- nested: a Rig Scenes inside rig A
local inner = mkctrl()
table.insert(ampA.fx, inner)
settle()
check(status(ctrlA) == 2 and status(inner) == 2, "outer and inner nested")
check(status(ctrlB) == 1, "rig B unaffected by A's nesting")
log = {}
ctrlA.params[1] = 2; step()
check(math.abs(ampA.fx[1].params[1] - 0.1) < 1e-9, "no recall while nested")
check(req(ctrlA, 1, 3) == -1, "requests rejected while nested")
table.remove(ampA.fx)
settle()
check(status(ctrlA) == 1, "A back to OK after removing inner")
check(math.abs(ampA.fx[1].params[1] - 0.9) < 1e-9, "pending scene applied after nesting resolved")

-- two on the same track
local twin = mkctrl()
table.insert(rigB.fx, twin)
settle()
check(status(ctrlB) == 2 and status(twin) == 2, "two on one track -> both nested")
table.remove(rigB.fx)
settle()
check(status(ctrlB) == 1, "B OK again")
check(has(ctrlB, 1) and has(ctrlB, 2), "B's scenes survive a second plugin coming and going on its track")

-- a Rig Scenes on a non-folder track right after rig B's folder is not nested
local solo = mkctrl()
table.insert(loose.fx, solo)
settle()
check(status(solo) == 1 and status(ctrlB) == 1, "adjacent rigs don't overlap")

-- duplicated rig: REAPER copies the tracks with their data, and the plugin
-- with its sliders; the copy's scenes are re-pointed at its own FX
local dup = mkctrl()
dup.params[1], dup.params[2], dup.params[3] = ctrlB.params[1], ctrlB.params[2], ctrlB.params[3]
local rigC = mktrack("rigC", 1, { dup }); rigC.pext = copy_pext(rigB)
local cabC = mktrack("cabC", -1, { mkfx("Cab", 4) }); cabC.pext = copy_pext(cabB)
table.insert(proj.tracks, rigC); table.insert(proj.tracks, cabC)
local slotB, keyB = ctrlB.params[2], ctrlB.params[3]
local n_before_dup = #undo_stack
settle()
check(#undo_stack == n_before_dup + 1 and undo_stack[#undo_stack].label == "Rig Scenes: register plugin",
  "copy's registration is one named undo point")
check(undo_stack[#undo_stack].flags == 2, "undo point covers FX state")
check(ctrlB.params[2] == slotB and ctrlB.params[3] == keyB, "original keeps slot and key")
check(dup.params[2] ~= slotB and dup.params[3] ~= keyB, "duplicate gets a new slot and key")
check(owns(dup) and owns(ctrlB), "both own their blocks")
check(status(dup) == 1, "duplicate rig OK")
check(has(dup, 1) and has(dup, 2), "duplicate has the original's scenes")
check(name_of(dup, 0) == "Djent/Chug", "duplicate has the original's names")
local dup1 = stored(rigC, "scene1") or ""
check(dup1:find(rigC.guid, 1, true) and dup1:find(cabC.fx[1].guid, 1, true), "copied scene points at the copy's tracks and FX")
check(not dup1:find(rigB.guid, 1, true) and not dup1:find(cabB.fx[1].guid, 1, true), "copied scene has nothing of the original")
check(not (stored(rigB, "scene1") or ""):find(cabC.fx[1].guid, 1, true), "original's scenes untouched")
local cabB_before = cabB.fx[1].params[1]
dup.params[1] = 2; step()
check(math.abs(cabC.fx[1].params[1] - 0.8) < 1e-9, "copy recalls on its own FX (scene 2)")
dup.params[1] = 1; step()
check(math.abs(cabC.fx[1].params[1] - 0.2) < 1e-9, "copy recalls on its own FX (scene 1)")
check(cabB.fx[1].params[1] == cabB_before, "original untouched by the copy's recalls")
local _, goneC, newC = rep(dup)
check(goneC == 0 and newC == 0, "copied scene recalls completely (nothing gone or new)")
cabC.fx[1].params[1] = 0.7
check(req(dup, 1, 3) == 1, "copy saves its own scene")
check(has(dup, 3) and not has(ctrlB, 3), "copy's new scene stays with the copy")

-- undo of the copy's registration puts the original's slot and key back on
-- the copy. Writing them again would recreate the undone point and clear
-- redo, so undo could never get past it: both rigs wait instead
local function count_writes()
  local n = 0
  for _, l in ipairs(log) do if l:find("SETPARAM p[12]=") then n = n + 1 end end
  return n
end
local function registrations()
  local n = 0
  for _, u in ipairs(undo_stack) do if u.label == "Rig Scenes: register plugin" then n = n + 1 end end
  return n
end
local dslot, dkey = dup.params[2], dup.params[3]
local n_undo, n_reg = #undo_stack, registrations()
log = {}
dup.params[2], dup.params[3] = ctrlB.params[2], ctrlB.params[3]
redo_desc = "Rig Scenes: register plugin"
settle()
check(count_writes() == 0 and #undo_stack == n_undo, "undone registration not written again while redo is possible")
check(dup.params[2] == ctrlB.params[2] and dup.params[3] == ctrlB.params[3], "copy's sliders left as undo put them")
check(status(ctrlB) == 5, "original on hold while the copy carries its slot and key")
check(req(ctrlB, 1, 4) == -1 and not has(ctrlB, 4), "requests refused on hold (the copy's would land on the original)")
local cab_hold = cabB.fx[1].params[1]
ctrlB.params[1] = 2; step()
check(cabB.fx[1].params[1] == cab_hold, "no recall on hold")
-- redo: the copy's own slot and key come back and are taken over as they are
dup.params[2], dup.params[3] = dslot, dkey
redo_desc = nil
settle()
check(count_writes() == 0 and registrations() == n_reg, "redo: nothing written")
check(status(ctrlB) == 1 and status(dup) == 1 and owns(dup) and owns(ctrlB), "redo: both rigs back")
check(math.abs(cabB.fx[1].params[1] - 0.8) < 1e-9, "scene chosen on hold applied")
check(undo_stack[#undo_stack].label:find("^Rig Scenes: recall scene 3") ~= nil, "as its own recall undo point")
-- undo again, then any edit (which clears redo): registered again, once
dup.params[2], dup.params[3] = ctrlB.params[2], ctrlB.params[3]
redo_desc = "Rig Scenes: register plugin"
settle()
check(status(ctrlB) == 5, "on hold again")
redo_desc = nil
settle()
check(count_writes() == 2, "after an edit: copy registered again")
check(registrations() == n_reg + 1 and undo_stack[#undo_stack].label == "Rig Scenes: register plugin",
  "as one named undo point")
check(dup.params[2] == dslot and owns(dup) and owns(ctrlB), "copy back on its own slot")
check(status(ctrlB) == 1 and status(dup) == 1, "both rigs OK")

-- undo of a new plugin's registration: it stays unregistered until redo or
-- an edit; nothing else is held
local nw = mkctrl()
local trN = mktrack("newrig", 0, { nw })
table.insert(proj.tracks, trN)
log = {}
settle()
check(owns(nw) and count_writes() == 2, "new plugin registered")
local nslot, nkey = nw.params[2], nw.params[3]
nw.params[2], nw.params[3] = 0, 0
redo_desc = "Rig Scenes: register plugin"
log = {}
settle()
check(count_writes() == 0 and nw.params[2] == 0, "undone registration of a new plugin not redone by the engine")
check(status(ctrlA) == 1 and status(ctrlB) == 1 and status(dup) == 1, "other rigs not held")
nw.params[2], nw.params[3] = nslot, nkey
redo_desc = nil
settle()
check(owns(nw) and count_writes() == 0, "redo: registered again without a write")
table.remove(proj.tracks)
settle()

-- a copy whose rig differs: only what matches by position and plugin is re-pointed
local dupA = mkctrl(); dupA.params[2] = ctrlA.params[2]; dupA.params[3] = ctrlA.params[3]
local rigD = mktrack("rigD", 1, { dupA, mkfx("Deelay", 5, false) }); rigD.pext = copy_pext(rigA)
local ampD = mktrack("ampD", 0, { mkfx("Fuzz", 10) })   -- not Ampbox
local eqD  = mktrack("eqD", -1, { mkfx("ProQ", 8) })
table.insert(proj.tracks, rigD); table.insert(proj.tracks, ampD); table.insert(proj.tracks, eqD)
settle()
check(status(dupA) == 1 and owns(dupA) and owns(ctrlA), "partial copy attached, original keeps its block")
local d1 = stored(rigD, "scene1") or ""
check(d1:find(eqD.fx[1].guid, 1, true) and d1:find(rigD.fx[2].guid, 1, true), "matching FX re-pointed")
check(not d1:find(ampD.fx[1].guid, 1, true), "a different plugin at the same position is not")
check(not d1:find(rigA.guid, 1, true) and not d1:find(eqA.fx[1].guid, 1, true), "everything that matched points at the copy")
log = {}
local fuzz_before = ampD.fx[1].params[1]
dupA.params[1] = 2; step()
check(ampD.fx[1].params[1] == fuzz_before, "the different plugin is not touched by recall")
check(ampA.fx[1].params[1] == 0.9, "the original's plugin isn't either")
local _, goneD, newD = rep(dupA)
check(goneD == 1 and newD == 1, "unmatched FX reported (gone 1, new 1)")
for _ = 1, 3 do table.remove(proj.tracks) end
settle()

-- undo reverts the hidden sliders: engine writes them back
local s0 = ctrlA.params[2]
ctrlA.params[2] = 0
step()
check(ctrlA.params[2] == s0, "slot slider restored after undo")

-- FX moved within the rig: scenes keep pointing at it, positions refreshed
local pq = table.remove(eqA.fx, 1)
table.insert(ampA.fx, pq)
settle()
check(stored(rigA, "scene1"):find(pq.guid, 1, true) ~= nil, "moved FX still in the scene")
table.remove(ampA.fx)
table.insert(eqA.fx, 1, pq)
settle()

-- outdated plugin version (no slot/key sliders) is ignored, never written to
local old = mkctrl(true)
local oldtr = mktrack("oldtr", 0, { old })
table.insert(proj.tracks, oldtr)
log = {}
settle()
local touched = false
for _, l in ipairs(log) do if l:find("^oldtr") then touched = true end end
check(not touched, "outdated plugin not touched")
check(status(ctrlA) == 1, "outdated plugin does not break others")
table.remove(proj.tracks)

-- controller moved to another track: re-adopt, no recall, its data moves along
log = {}
check(stored(loose, "active") ~= nil, "solo stored its state on its track")
table.remove(loose.fx) -- solo
local moved_to = mktrack("moved", 0, {})
table.insert(proj.tracks, moved_to)
table.insert(moved_to.fx, solo)
settle()
check(status(solo) == 1, "moved controller re-attached")
local recalls = 0
for _, l in ipairs(log) do if not l:find("SETPARAM") then recalls = recalls + 1 end end
check(recalls == 0, "move does not trigger a recall")
check(stored(moved_to, "active") ~= nil and keys_on(loose) == 0, "its data moved to the new track")

-- error in one cycle: all blocks show error, loop survives
throw_on_get = true
ctrlA.params[1] = 1; step()
check(status(ctrlA) == 4 and status(ctrlB) == 4, "error shown on all rigs")
check(prevent == 0, "PreventUIRefresh balanced after error")
check(deferred ~= nil, "loop survives")
clock = clock + 6; step(2)
check(status(ctrlA) == 1, "recovers")

-- leftovers: a track whose Rig Scenes was removed loses its scenes; undo
-- (the plugin coming back) brings them back
local console_before = #console
local nB = keys_on(rigB)
check(nB >= 5, "B has stored keys")
local slotB2 = ctrlB.params[2]
check(rigB.fx[1] == ctrlB, "B's controller is first on its track")
table.remove(rigB.fx, 1)
settle()
check(keys_on(rigB) == 0, "scenes taken off the track")
check(keys_on(rigA) > 0 and has(ctrlA, 1), "other rig's scenes kept")
check(gmem[1000 + slotB2 * 512] == 0, "removed plugin's block released")

table.insert(rigB.fx, 1, ctrlB)
settle()
check(keys_on(rigB) == nB, "plugin back: every key back")
check(owns(ctrlB) and status(ctrlB) == 1, "restored plugin attached")
check(has(ctrlB, 1) and has(ctrlB, 2) and name_of(ctrlB, 0) == "Djent/Chug", "restored scenes and names shown")
ctrlB.params[1] = 1; step()
cabB.fx[1].params[1] = 0.3
ctrlB.params[1] = 2; step()
check(math.abs(cabB.fx[1].params[1] - 0.8) < 1e-9, "restored scene recalls")

-- REAPER's own undo restored the track already: that wins, nothing is doubled
local keepB = copy_pext(rigB)
table.remove(rigB.fx, 1)
settle()
rigB.pext = { ["P_EXT:RigScenes_v"] = "1", ["P_EXT:RigScenes_name0"] = "Native" }
table.insert(rigB.fx, 1, ctrlB)
settle()
check(name_of(ctrlB, 0) == "Native" and not has(ctrlB, 1), "track data restored by REAPER's undo is used as is")
rigB.pext = keepB
settle()
check(has(ctrlB, 1) and name_of(ctrlB, 0) == "Djent/Chug", "changed track data shows up")

-- a new Rig Scenes on the same track gets the track's scenes back
table.remove(rigB.fx, 1)
settle()
local fresh = mkctrl()
table.insert(rigB.fx, 1, fresh)
settle()
check(status(fresh) == 1 and has(fresh, 1) and has(fresh, 2), "new plugin on the same track: its scenes are back")
table.remove(rigB.fx, 1)
table.insert(rigB.fx, 1, ctrlB)
settle()
check(owns(ctrlB) and has(ctrlB, 1), "B back")

-- still on the track elsewhere: input FX chain
table.remove(rigB.fx, 1)
rigB.rec = { ctrlB }
settle()
check(keys_on(rigB) == nB, "plugin in the track's input FX chain: scenes stay")
rigB.rec = nil

-- only inside the track's state (frozen, container, take FX): scenes stay,
-- and that slow check is not repeated on every scan
rigB.state_extra = "<FREEZE\n<JS RigScenes/rig_scenes.jsfx\n>"
local reads = chunk_reads
clock = clock + 11; step(2) -- periodic sweep looks into the track's state
check(chunk_reads > reads, "track state was looked into")
check(keys_on(rigB) == nB, "plugin inside the track's state: scenes stay")
reads = chunk_reads
clock = clock + 15; step(2)
check(chunk_reads == reads, "track state not re-read before the recheck interval")
rigB.state_extra = nil -- now really gone
clock = clock + 31; step(2)
check(keys_on(rigB) == 0, "gone for good: taken off after the recheck")
table.insert(rigB.fx, 1, ctrlB)
settle()
check(keys_on(rigB) == nB and owns(ctrlB), "and still restorable")

-- data on a track that never had a Rig Scenes (here) is taken off too
loose.pext = { ["P_EXT:RigScenes_v"] = "1", ["P_EXT:RigScenes_scene0"] = "T {X} 0 1", ["P_EXT:Other_thing"] = "x" }
clock = clock + 11; step(2)
check(keys_on(loose) == 0, "leftover data taken off")
check(loose.pext["P_EXT:Other_thing"] == "x", "other extensions' data untouched")
check(keys_on(rigA) > 0 and has(ctrlA, 1) and keys_on(rigB) == nB, "live rigs keep everything")
check(#console == console_before, "no engine errors")
check(prevent == 0, "PreventUIRefresh balanced")

-- project switch releases every block
local slots_before = { ctrlA.params[2], ctrlB.params[2] }
local rigB_data = copy_pext(rigB)
proj = { tracks = {}, fn = "/tmp/other.rpp" }
step(2)
check(gmem[1000 + slots_before[1] * 512] == 0 and gmem[1000 + slots_before[1] * 512 + 1] == 0, "blocks released on project switch")

-- rig B inserted from a track template into another project: new GUIDs
-- everywhere, the original nowhere; the scenes come along and are re-pointed
do
  local t = mkctrl()
  t.params[2], t.params[3] = ctrlB.params[2], ctrlB.params[3] -- saved in the template
  local rigT = mktrack("rigT", 1, { t }); rigT.pext = copy_pext({ pext = rigB_data })
  local cabT = mktrack("cabT", -1, { mkfx("Cab", 4) })
  proj = { tracks = { rigT, cabT }, fn = "/tmp/template.rpp" }
  step(3)
  check(owns(t) and status(t) == 1, "template rig attached")
  check(has(t, 1) and has(t, 2) and name_of(t, 0) == "Djent/Chug", "template rig has its scenes and names")
  local s1 = stored(rigT, "scene1") or ""
  check(s1:find(cabT.fx[1].guid, 1, true) and s1:find(rigT.guid, 1, true), "re-pointed at its own tracks and FX")
  check(not s1:find(cabB.fx[1].guid, 1, true), "nothing of the original left")
  cabT.fx[1].params[1] = 0.5
  t.params[1] = 2; step()
  check(math.abs(cabT.fx[1].params[1] - 0.8) < 1e-9, "template rig recalls")
  local _, g, n = rep(t)
  check(g == 0 and n == 0, "complete recall")

  -- a Rig Scenes copied on its own onto a new track starts empty
  local lone = mkctrl(); lone.params[2], lone.params[3] = t.params[2], t.params[3]
  local trL = mktrack("lone", 0, { lone })
  table.insert(proj.tracks, trL)
  settle()
  check(owns(lone) and owns(t) and not has(lone, 1) and not has(lone, 2), "plugin copied alone starts empty")
end
---------------------------------------------------------------------------
-- pre-release review fixes, each in a project of its own
local function open_project(fn, tracks) proj = { tracks = tracks, fn = fn }; step(3) end
local function amp_value(tr, key) return (stored(tr, key) or ""):match("\nF %S+ %d ([^,]*),") end

-- copies the engine can't use (input FX, inside a container, on the master)
-- lose the slot and key of the plugin they were copied from
do
  local c = mkctrl()
  local rig = mktrack("rig", 1, { c })
  local amp = mktrack("amp", -1, { mkfx("Amp", 4) })
  local other = mktrack("other", 0, { mkfx("Synth", 4) })
  open_project("/tmp/strays.rpp", { rig, amp, other })
  check(req(c, 1, 2) == 1, "strays: original saves scene 3")
  local function borrowed() local x = mkctrl(); x.params[2], x.params[3] = c.params[2], c.params[3]; return x end
  local in_rec, in_box, on_master = borrowed(), borrowed(), borrowed()
  other.rec = { in_rec }
  local box = mkfx("Container", 0); box.children = { mkfx("Comp", 3), in_box }
  table.insert(other.fx, box)
  MASTER.fx = { on_master }
  local regs = registrations()
  settle()
  check(registrations() == regs + 1, "strays: one register point clears them all")
  check(in_rec.params[2] == 0 and in_rec.params[3] == 0, "strays: input FX copy cleared")
  check(in_box.params[2] == 0 and in_box.params[3] == 0, "strays: copy inside a container cleared")
  check(on_master.params[2] == 0 and on_master.params[3] == 0, "strays: copy on the master cleared")
  check(owns(c) and status(c) == 1, "strays: original keeps its block")
  check(req(in_rec, 2, 2) == -1 and stored(rig, "scene2") ~= nil, "strays: a copy's request is refused")
  -- undo of that point: not written again while redo is possible, the original waits
  in_rec.params[2], in_rec.params[3] = c.params[2], c.params[3]
  redo_desc = "Rig Scenes: register plugin"
  regs = registrations(); settle()
  check(registrations() == regs and in_rec.params[2] == c.params[2], "strays: not cleared again while redo is possible")
  check(status(c) == 5, "strays: the original is on hold meanwhile")
  redo_desc = nil; settle()
  check(in_rec.params[2] == 0 and status(c) == 1, "strays: cleared again after an edit")
  MASTER.fx = {}
end

-- positions follow the rig: tracks reordered after saving, then the rig is
-- duplicated; the copy's scene lands on the matching tracks
do
  local c = mkctrl()
  local rig = mktrack("rig", 1, { c })
  local g1 = mktrack("g1", 0, { mkfx("Gateway", 4) })
  local g2 = mktrack("g2", -1, { mkfx("Gateway", 4) })
  open_project("/tmp/reorder.rpp", { rig, g1, g2 })
  g1.fx[1].params[1], g2.fx[1].params[1], g1.vol = 0.1, 0.9, 0.5
  check(req(c, 1, 0) == 1, "reorder: scene 1 saved")
  g1.fdepth, g2.fdepth = -1, 0
  proj.tracks = { rig, g2, g1 }
  settle()
  local d = mkctrl(); d.params[1], d.params[2], d.params[3] = c.params[1], c.params[2], c.params[3]
  local rigD = mktrack("rigD", 1, { d }); rigD.pext = copy_pext(rig)
  local g2D = mktrack("g2D", 0, { mkfx("Gateway", 4) })
  local g1D = mktrack("g1D", -1, { mkfx("Gateway", 4) })
  for _, t in ipairs({ rigD, g2D, g1D }) do table.insert(proj.tracks, t) end
  settle()
  d.params[1] = 1; step(); d.params[1] = 0; step()
  check(g1D.fx[1].params[1] == 0.1 and g2D.fx[1].params[1] == 0.9, "reorder: copy's FX get the matching values")
  check(g1D.vol == 0.5 and g2D.vol == 1, "reorder: copy's tracks get the matching volumes")
end

-- the original rig is never re-pointed: a track deleted and an unrelated one
-- added in its place stays untouched, even after the project is reopened
do
  local c = mkctrl()
  local rig = mktrack("rig", 1, { c })
  local di = mktrack("di", -1, { mkfx("Amp", 4) })
  open_project("/tmp/orig.rpp", { rig, di })
  di.mute = 1; check(req(c, 1, 1) == 1, "original: scene 2 mutes DI")
  di.mute = 0; check(req(c, 1, 0) == 1, "original: scene 1 saved")
  local reamp = mktrack("reamp", -1, { mkfx("Synth", 4) })
  open_project("/tmp/orig-reopened.rpp", { rig, reamp })
  c.params[1] = 1; step()
  check(reamp.mute == 0, "original: the new track is not taken for the deleted one")
  local _, gone = rep(c)
  check(gone == 2, "original: the deleted track and its plugin show as gone")
end

-- SAVE versus a scene change in the same cycle, and while recall is paused
do
  local c = mkctrl()
  local rig = mktrack("rig", 1, { c })
  local amp = mktrack("amp", -1, { mkfx("Amp", 4) })
  open_project("/tmp/order.rpp", { rig, amp })
  amp.fx[1].params[1] = 0.5; check(req(c, 1, 4) == 1, "order: scene 5 saved")
  amp.fx[1].params[1] = 0.1; check(req(c, 1, 0) == 1, "order: scene 1 saved")
  amp.fx[1].params[1] = 0.2
  c.params[1] = 4 -- a footswitch moves to scene 5 as SAVE (scene 1) is clicked
  check(req(c, 1, 0) == 1, "order: SAVE accepted")
  check(amp_value(rig, "scene0") == "0.2", "order: scene 1 got the sound SAVE was clicked on")
  check(amp.fx[1].params[1] == 0.5, "order: then scene 5 is recalled")
  amp.fx[1].params[1] = 0.3
  c.params[1] = 0 -- the slider moves to scene 1, and SAVE (scene 1) comes in the same cycle
  check(req(c, 1, 0) == 1, "order: SAVE into the scene just switched to")
  check(amp_value(rig, "scene0") == "0.2", "order: it switches first, so scene 1 keeps its own sound")
  global_override = 4 -- latch: recall paused
  c.params[1] = 4; step()
  check(status(c) == 3 and gmem[blk(c) + 24] == 0, "paused: the rig still holds scene 1")
  check(req(c, 1, 4) == -1, "paused: SAVE into the scene the slider shows is refused")
  check(amp_value(rig, "scene4") == "0.5", "paused: scene 5 keeps its sound")
  check(req(c, 1, 2) == 1, "paused: saving into another scene works")
  global_override = -1; step()
  check(amp.fx[1].params[1] == 0.5 and gmem[blk(c) + 24] == 4, "unpaused: scene 5 recalled")
end

-- cut and paste onto another track: the scenes follow the plugin
do
  local c = mkctrl()
  local rig = mktrack("rig", 1, { c })
  local amp = mktrack("amp", -1, { mkfx("Amp", 4) })
  local other = mktrack("other", 0, {})
  open_project("/tmp/paste.rpp", { rig, amp, other })
  check(req(c, 1, 0) == 1 and req(c, 1, 1) == 1, "paste: two scenes saved")
  table.remove(rig.fx, 1)
  settle()
  check(keys_on(rig) == 0, "paste: taken off the track it was cut from")
  table.insert(other.fx, c)
  settle()
  check(owns(c) and has(c, 0) and has(c, 1), "paste: the pasted plugin has its scenes")
  check(keys_on(other) > 0 and keys_on(rig) == 0, "paste: stored on its new track")
end

-- an offline plugin keeps its stored values when its scene is saved again
do
  local c = mkctrl()
  local rig = mktrack("rig", 1, { c })
  local amp = mktrack("amp", -1, { mkfx("Amp", 4) })
  open_project("/tmp/offline.rpp", { rig, amp })
  amp.fx[1].params[1] = 0.8; check(req(c, 1, 1) == 1, "offline: scene 2 saved")
  local n = amp.fx[1].n
  amp.fx[1].offline, amp.fx[1].n = true, 0
  check(req(c, 1, 1) == 1, "offline: scene 2 saved again")
  check(amp_value(rig, "scene1") == "0.8", "offline: its stored values are kept")
  amp.fx[1].offline, amp.fx[1].n = false, n
end

-- a copy opened where the plugin lives in another folder is still matched
do
  local c = mkctrl()
  local rig = mktrack("rig", 1, { c })
  local amp = mktrack("amp", -1, { mkfx("C:\\VST\\Amp.dll<123", 4) })
  open_project("/tmp/win.rpp", { rig, amp })
  amp.fx[1].params[1] = 0.7; check(req(c, 1, 2) == 1, "ident: scene saved")
  local t = mkctrl(); t.params[2], t.params[3] = c.params[2], c.params[3]
  local rigM = mktrack("rigM", 1, { t }); rigM.pext = copy_pext(rig)
  local ampM = mktrack("ampM", -1, { mkfx("/Library/Audio/Plug-Ins/VST/Amp.dll<123", 4) })
  open_project("/tmp/mac.rpp", { rigM, ampM })
  t.params[1] = 2; step()
  check(ampM.fx[1].params[1] == 0.7, "ident: plugin installed in another folder still matched")

  -- idle: periodic scans don't re-read the stored scenes
  local reads = scene_reads
  for _ = 1, 5 do clock = clock + 3; step(2) end
  check(scene_reads == reads, "idle scans don't re-read stored scenes")
end

check(prevent == 0, "PreventUIRefresh balanced")

-- newer engine takes over
gmem[9] = 4242; step()
check(deferred == nil, "old engine exits")

print(("%d passed, %d failed"):format(passes, fails))
os.exit(fails == 0 and 0 or 1)
