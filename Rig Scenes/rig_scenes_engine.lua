-- @description Rig Scenes: scene switcher for multi-track rigs
-- @author Max Baryshnikov
-- @link https://github.com/Mephius/reaper-tools/tree/main/Rig%20Scenes
-- @version 1.2.0
-- @changelog
--   Up to 16 scenes per rig. Choose how many the plugin shows (4, 8, 12 or
--   16) in its header or right-click menu; hiding scenes deletes nothing.
--   New parameters "Go to scene 9" to "Go to scene 16"; existing footswitch
--   assignments keep working. A knob or button learned to the Scene parameter
--   itself now spans 16 scenes.
--   The plugin shows a red bar as soon as the engine stops.
--   Restart the engine and reopen the project after updating.
-- @provides
--   [effect] rig_scenes.jsfx
-- @about
--   # Rig Scenes
--
--   Switch between up to 16 scenes across a whole multi-track rig: a folder
--   track and every track inside it. A scene stores the parameters and on/off
--   state of every plugin in the rig, plus each track's volume and mute.
--
--   Setup:
--
--   1. Put the "Rig Scenes" JSFX directly in the FX chain of the rig's folder
--      (parent) track.
--   2. Run the action "rig_scenes_engine.lua". It is a background script that
--      does the switching; run it again to stop it.
--   3. Dial in a sound and click SAVE in the plugin to store it in the active
--      scene. Click a scene to switch to it; right-click a scene to save into
--      it, rename it, clear it or assign a MIDI footswitch to it.
--
--   The Scene parameter can be automated. Scenes are stored on the rig's track, so they travel with
--   duplicated tracks and track templates. Full guide:
--   https://github.com/Mephius/reaper-tools/tree/main/Rig%20Scenes

-- Copyright (c) 2026 Max Baryshnikov
-- SPDX-License-Identifier: MIT (see LICENSE in the repository)
--
-- How it works
--
-- Background script. Watches every Rig Scenes JSFX (rig_scenes.jsfx) in the
-- active project. Each one controls a "rig": its own track plus all
-- tracks inside that track's folder. When its Scene parameter changes, the
-- engine recalls the stored state of every FX in that rig: parameter values,
-- FX on/off, track volume and mute. It also handles the save/clear/rename/
-- MIDI learn requests sent from the JSFX UIs.
--
-- Footswitches use the JSFX's "Go to scene N" parameters: when one goes from 0
-- to 1 the engine moves the Scene parameter there and recalls that scene, as
-- one undo point. Going back to 0 (the button's release) does nothing.
--
-- Several Rig Scenes per project are fine, one per rig. Rigs must not overlap:
-- a Rig Scenes inside another one's folder (or two on one track) disables
-- both until one is removed.
--
-- Scenes and names are stored on the rig's own track (track extension data
-- "RigScenes_*"), so they travel with it: duplicated tracks, track templates
-- and tracks copied to another project all bring their scenes along, and so
-- does the plugin when it is moved (or cut and pasted) to another track. Each
-- scene also records where every track and FX sits in the rig, so a copy's
-- scenes are re-pointed at its own tracks and FX by position (an FX only
-- where the plugin at that position is the same plugin). The original rig is
-- never re-pointed: what was deleted from it stays "gone". Save, clear and
-- rename are undo points, and so is each scene switch that changes
-- something ("Rig Scenes: recall scene N"). Undo/redo of a switch is one
-- step and brings back the sound as it was, tweaks included: the engine
-- does not recall over it. Removing a Rig Scenes removes its scenes from the
-- track (undo brings them back). Scenes stored by older versions in the
-- project are moved onto the track the first time the engine sees the rig.
--
-- A new or copied Rig Scenes gets its slot and key written into its hidden
-- sliders: one undo point, "Rig Scenes: register plugin". Undoing it does not
-- start a tug of war: while REAPER can redo, the engine does not write the
-- sliders again but puts the plugin (and the rig it was copied from) on
-- hold until the user redoes or makes any edit. Copies the engine can't use
-- (master track, input or monitoring FX, inside a container, or past the
-- limit of 64) get the slot and key they borrowed cleared the same way, so
-- they never act on the rig they were copied from.
--
-- While recall is paused (see Limits) the rig keeps the sound it has: SAVE
-- into the scene the slider moved to is refused until recall catches up.
--
-- Run once per REAPER session (or start it from Scripts/__startup.lua).
-- Run it again to stop it. If a second copy is started, the newer one takes
-- over and the older one exits.
--
-- Limits:
-- * Rig Scenes must sit directly in a track's main FX chain; up to 64 per project;
-- * only the active project tab is followed;
-- * FX inside containers, input/monitoring FX and sends are not part of scenes;
-- * an offline plugin keeps the values it was saved with;
-- * recall is paused while a rig track (or the global override) is in
--   touch/latch/write automation mode, so a recall never writes envelopes;
-- * scene changes are polled ~30x per second: not sample-accurate, and
--   automated scene changes are not followed during offline render.

local NS        = "RigScenes"  -- gmem namespace, must match options:gmem in the JSFX
local EXT       = "RigScenes"  -- project ext-state section used by older versions
local PEXT      = "P_EXT:RigScenes_" -- track extension data, one value per key below
local MARK      = "v"          -- set on every track that holds Rig Scenes data
local NSCENES   = 16
local NAME_LEN  = 32           -- bytes per name in gmem, including the terminating 0
local MAX_SLOTS = 64
local SLOT_BASE, SLOT_SIZE = 1000, 512
-- Scenes 9-16 don't fit in the block above. They have a second one, so that a
-- plugin of an older version, still loaded after an update, keeps working.
local BLOCK_SCENES = 8
local MORE_BASE = 40000
local MAX_KEY   = 16777215
local UNDO_TRACKCFG = 1        -- undo state flag that covers track extension data
local UNDO_FX = 2              -- undo state flag that covers FX (the plugin's hidden sliders)

-- gmem layout (see rig_scenes.jsfx). Global part:
local G = {
  REQ_SEQ = 0, REQ_SCN = 1, HEARTBEAT = 2, ACK_SEQ = 3, REQ_OP = 4,
  REQ_SLOT = 5, BUSY = 6, REQ_KEY = 7, ACK_RESULT = 8, ENGINE_ID = 9,
  SCENES = 10, -- number of scenes this engine handles (0 before 1.2.0: 8)
  REQ_STR = 50,
}
-- one block per Rig Scenes instance at SLOT_BASE + slot * SLOT_SIZE:
local S = {
  KEY = 0, STATUS = 1, NAMES_VER = 2,
  HAS_DATA = 10,
  REP_SCENE = 20, REP_GONE = 21, REP_NEW = 22, REP_CHANGED = 23,
  LOADED = 24, -- scene whose sound the rig holds (-1 = not known yet)
  GO_SEQ = 25, GO_SCN = 26, -- a "Go to scene" press, latched by the JSFX
  NAMES = 100,
}
local ST_DETACHED, ST_OK, ST_NESTED, ST_PAUSED, ST_ERROR, ST_HOLD = 0, 1, 2, 3, 4, 5
local OP_SAVE, OP_CLEAR, OP_RENAME, OP_LEARN = 1, 2, 3, 4
local P_SCENE, P_SLOT, P_KEY, MIN_PARAMS = 0, 1, 2, 6 -- JSFX sliders (+3 REAPER pseudo-params)
local P_GO = 3                 -- "Go to scene 1"; 1.1.0 has 8 of these sliders, older versions none
local CMD_LEARN = 41144        -- FX: Set MIDI learn for last touched FX parameter

-- everything a rig stores
local KEYS = { "active" }
for s = 0, NSCENES - 1 do KEYS[#KEYS + 1] = "scene" .. s; KEYS[#KEYS + 1] = "name" .. s end

---------------------------------------------------------------------------
-- helpers

-- cut to at most max bytes without splitting a UTF-8 character
local function clip(s, max)
  if #s <= max then return s end
  local cut = max + 1
  while cut > 1 and s:byte(cut) >= 0x80 and s:byte(cut) < 0xC0 do cut = cut - 1 end
  return s:sub(1, cut - 1)
end

-- "|" separates menu items in the JSFX: never let it into a name
local function clean_name(s)
  s = s:match("^%s*(.-)%s*$")
  s = s:gsub("|", "/"):gsub("%c", "")
  return clip(s, NAME_LEN - 1)
end

local function gmem_read_str(base, max)
  local t = {}
  for k = 0, max - 1 do
    local c = math.floor(reaper.gmem_read(base + k))
    if c <= 0 then break end
    t[#t + 1] = string.char(c % 256)
  end
  return table.concat(t)
end

local function gmem_write_str(base, max, s)
  s = clip(s, max - 1)
  for k = 1, #s do reaper.gmem_write(base + k - 1, s:byte(k)) end
  reaper.gmem_write(base + #s, 0)
end

local function slot_base(slot) return SLOT_BASE + slot * SLOT_SIZE end

local function get_ext(proj, key)
  local _, v = reaper.GetProjExtState(proj, EXT, key)
  return v or ""
end

-- track storage; an empty value removes the key
local function tget(tr, name)
  local ok, v = reaper.GetSetMediaTrackInfo_String(tr, PEXT .. name, "", false)
  return ok and v or ""
end
local function tset(tr, name, v) reaper.GetSetMediaTrackInfo_String(tr, PEXT .. name, v, true) end

local function iget(i, name) return tget(i.tr, name) end
local function iset(i, name, v)
  if v ~= "" and tget(i.tr, MARK) == "" then tset(i.tr, MARK, "1") end
  tset(i.tr, name, v)
end

local function is_controller_ident(ident)
  return ("/" .. ident:lower()):find("[/\\]rig_scenes%.jsfx") ~= nil
end

local function fx_ident(tr, f)
  local ok, ident = reaper.TrackFX_GetNamedConfigParm(tr, f, "fx_ident")
  return ok and ident or ""
end

-- plugin identity without the folder it is installed in: plugin paths differ
-- between machines and operating systems
local function ident_key(ident)
  return (ident:lower():match("[^/\\]*$"))
end

-- the FX inside a container (empty for any other FX)
local function container_items(tr, f)
  local items = {}
  local ok, n = reaper.TrackFX_GetNamedConfigParm(tr, f, "container_count")
  for k = 0, (ok and tonumber(n) or 0) - 1 do
    local ok2, idx = reaper.TrackFX_GetNamedConfigParm(tr, f, "container_item." .. k)
    idx = ok2 and tonumber(idx)
    if idx then items[#items + 1] = idx end
  end
  return items
end

local function param_int(tr, fx, p)
  return math.floor(reaper.TrackFX_GetParam(tr, fx, p) + 0.5)
end

-- the controller's track plus every track inside its folder
local function scope_tracks(proj, ctrl_tr)
  local list = { ctrl_tr }
  local base = reaper.GetTrackDepth(ctrl_tr)
  local next_idx = math.floor(reaper.GetMediaTrackInfo_Value(ctrl_tr, "IP_TRACKNUMBER")) -- 1-based = next track's 0-based index
  for t = next_idx, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, t)
    if reaper.GetTrackDepth(tr) <= base then break end
    list[#list + 1] = tr
  end
  return list
end

-- would parameter changes on these tracks be recorded as automation?
local function automation_writing(tracks)
  local g = reaper.GetGlobalAutomationOverride() -- -1 none, 0 trim, 1 read, 2 touch, 3 write, 4 latch, 5 bypass
  if g >= 2 and g <= 4 then return true end
  if g ~= -1 then return false end
  for _, tr in ipairs(tracks) do
    local m = reaper.GetMediaTrackInfo_Value(tr, "I_AUTOMODE") -- 2 touch, 3 write, 4 latch
    if m >= 2 and m <= 4 then return true end
  end
  return false
end

-- REAPER's own pseudo-params (on/off is stored separately), cached per FX
local pseudo_cache = {}
local function pseudo_params(tr, fx, guid, n)
  local c = pseudo_cache[guid]
  if not c or c.n ~= n then
    c = { n = n, skip = {} }
    for _, ident in ipairs({ ":bypass", ":delta" }) do
      local p = reaper.TrackFX_GetParamFromIdent(tr, fx, ident)
      if p and p >= 0 then c.skip[p] = true end
    end
    pseudo_cache[guid] = c
  end
  return c.skip
end

---------------------------------------------------------------------------
-- capture / apply
--
-- Text format, one line per track / FX, each followed by where it sat:
--   T <trackGUID> <mute> <volume>
--   P <trackGUID> <track position in the rig, 1 = the controller's track>
--   F <fxGUID> <enabled> <p0>,<p1>,...   normalized values, one per parameter
--                                         (empty = not stored); the number of
--                                         values is the plugin's parameter count
--   P <fxGUID> <track position>:<FX index> <fx_ident>
-- Scenes saved by older versions have no P lines; they get them when the rig
-- is next attached.

local function p_track(guid, j) return ("P %s %s"):format(guid, j) end
local function p_fx(guid, pos, ident) return ("P %s %s %s"):format(guid, pos, ident) end

-- prev: what the scene held so far. An offline plugin has no parameters to
-- read, so its stored values are kept instead of being wiped.
local function capture(proj, ctrl_tr, ctrl_guid, prev)
  local prev_vals = {}
  for line in (prev or ""):gmatch("[^\n]+") do
    local guid, vals = line:match("^F (%S+) %S+ ?(.*)$")
    if guid then prev_vals[guid] = vals end
  end
  local out = {}
  for j, tr in ipairs(scope_tracks(proj, ctrl_tr)) do
    local tg = reaper.GetTrackGUID(tr)
    out[#out + 1] = ("T %s %d %.12g"):format(tg,
      math.floor(reaper.GetMediaTrackInfo_Value(tr, "B_MUTE")),
      reaper.GetMediaTrackInfo_Value(tr, "D_VOL"))
    out[#out + 1] = p_track(tg, j)
    for f = 0, reaper.TrackFX_GetCount(tr) - 1 do
      local guid = reaper.TrackFX_GetFXGUID(tr, f)
      if guid ~= ctrl_guid then
        local vals = prev_vals[guid]
        if not (vals and reaper.TrackFX_GetOffline(tr, f)) then
          local n = reaper.TrackFX_GetNumParams(tr, f)
          local skip, t = pseudo_params(tr, f, guid, n), {}
          for p = 0, n - 1 do
            t[p + 1] = skip[p] and "" or ("%.10g"):format(reaper.TrackFX_GetParamNormalized(tr, f, p))
          end
          vals = table.concat(t, ",")
        end
        out[#out + 1] = ("F %s %d %s"):format(guid, reaper.TrackFX_GetEnabled(tr, f) and 1 or 0, vals)
        out[#out + 1] = p_fx(guid, j .. ":" .. f, fx_ident(tr, f))
      end
    end
  end
  return table.concat(out, "\n")
end

local function split_values(s)
  local vals = {}
  if s == "" then return vals end
  for v in (s .. ","):gmatch("([^,]*),") do vals[#vals + 1] = v end
  return vals
end

-- Returns counts of what could not be restored: gone (saved track/FX no longer
-- exists), new (FX added after saving, left as is), changed (parameter count
-- differs: plugin updated or replaced, only on/off restored).
--
-- Order keeps switches clean: mute / turn off / lower volume first, then
-- parameters, then turn on / unmute / raise volume. Only values that differ
-- from the current state are touched.
-- before_write() is called before every change it makes (opens the undo point)
local function apply(proj, ctrl_tr, ctrl_guid, data, before_write)
  local tracks, fxs = {}, {}
  for _, tr in ipairs(scope_tracks(proj, ctrl_tr)) do
    tracks[reaper.GetTrackGUID(tr)] = tr
    for f = 0, reaper.TrackFX_GetCount(tr) - 1 do
      local guid = reaper.TrackFX_GetFXGUID(tr, f)
      if guid ~= ctrl_guid then fxs[guid] = { tr = tr, f = f, guid = guid } end
    end
  end

  local tl, fl, gone, new, changed = {}, {}, 0, 0, 0
  for line in data:gmatch("[^\n]+") do
    local kind, guid, a, rest = line:match("^(%u) (%S+) (%S+) ?(.*)$")
    if kind == "T" then
      local tr, mute, vol = tracks[guid], tonumber(a), tonumber(rest)
      if not tr then gone = gone + 1
      elseif mute and vol then tl[#tl + 1] = { tr = tr, mute = mute, vol = vol } end
    elseif kind == "F" then
      local loc = fxs[guid]
      if not loc then gone = gone + 1
      else
        loc.seen = true
        fl[#fl + 1] = { tr = loc.tr, f = loc.f, guid = guid, on = a == "1", vals = rest }
      end
    end
  end
  for _, loc in pairs(fxs) do
    if not loc.seen then new = new + 1 end
  end

  local function body()
    for _, t in ipairs(tl) do
      if t.mute == 1 and reaper.GetMediaTrackInfo_Value(t.tr, "B_MUTE") == 0 then
        before_write(); reaper.SetMediaTrackInfo_Value(t.tr, "B_MUTE", 1)
      end
      if t.vol < reaper.GetMediaTrackInfo_Value(t.tr, "D_VOL") - 1e-9 then
        before_write(); reaper.SetMediaTrackInfo_Value(t.tr, "D_VOL", t.vol)
      end
    end
    for _, x in ipairs(fl) do
      if not x.on and reaper.TrackFX_GetEnabled(x.tr, x.f) then before_write(); reaper.TrackFX_SetEnabled(x.tr, x.f, false) end
    end

    for _, x in ipairs(fl) do
      local n, vals = reaper.TrackFX_GetNumParams(x.tr, x.f), split_values(x.vals)
      if #vals ~= n then
        changed = changed + 1 -- values would land on the wrong parameters: don't guess
      else
        local skip = pseudo_params(x.tr, x.f, x.guid, n)
        for p = 0, n - 1 do
          local nv = not skip[p] and tonumber(vals[p + 1])
          if nv and math.abs(reaper.TrackFX_GetParamNormalized(x.tr, x.f, p) - nv) > 1e-7 then
            before_write(); reaper.TrackFX_SetParamNormalized(x.tr, x.f, p, nv)
          end
        end
      end
    end

    for _, x in ipairs(fl) do
      if x.on and not reaper.TrackFX_GetEnabled(x.tr, x.f) then before_write(); reaper.TrackFX_SetEnabled(x.tr, x.f, true) end
    end
    for _, t in ipairs(tl) do
      if t.vol > reaper.GetMediaTrackInfo_Value(t.tr, "D_VOL") + 1e-9 then
        before_write(); reaper.SetMediaTrackInfo_Value(t.tr, "D_VOL", t.vol)
      end
      if t.mute == 0 and reaper.GetMediaTrackInfo_Value(t.tr, "B_MUTE") ~= 0 then
        before_write(); reaper.SetMediaTrackInfo_Value(t.tr, "B_MUTE", 0)
      end
    end
  end

  reaper.PreventUIRefresh(1)
  local ok, err = pcall(body)
  reaper.PreventUIRefresh(-1) -- always balanced, even on error
  if not ok then error(err, 0) end
  return gone, new, changed
end

---------------------------------------------------------------------------
-- re-pointing scenes at a rig's own tracks and FX
--
-- A duplicated rig, or one inserted from a track template or copied from
-- another project, has new track and FX GUIDs, while its scenes still name
-- the originals. Such a copy is told apart by the scene's first line, which
-- names the controller's own track. In a copy, each GUID that isn't in the
-- rig is mapped by the position its P line records: the track at the same
-- position, or the FX at the same position when it is the same plugin.
-- GUIDs that are in the rig are kept (so moving FX around inside a rig is
-- fine) and their P lines refreshed whenever the rig's layout changes, so a
-- copy made later maps by where things are now. What can't be mapped, and
-- anything missing from the original rig itself, is left as is and shows up
-- as "gone" on recall.

-- where every track and FX of a rig is, by position
local function rig_layout(proj, i)
  local L = { track_pos = {}, track_at = {}, fx = {}, fx_at = {} }
  for j, tr in ipairs(scope_tracks(proj, i.tr)) do
    local tg = reaper.GetTrackGUID(tr)
    L.track_pos[tg], L.track_at[j] = j, tg
    for f = 0, reaper.TrackFX_GetCount(tr) - 1 do
      local x = { guid = reaper.TrackFX_GetFXGUID(tr, f), pos = j .. ":" .. f, ident = fx_ident(tr, f) }
      L.fx[x.guid], L.fx_at[x.pos] = x, x
    end
  end
  return L
end

local function rebind_scene(data, L, own_track)
  local first = data:match("^T (%S+)")
  local is_copy = first ~= nil and first ~= own_track
  local refs, where = {}, {}
  for line in data:gmatch("[^\n]+") do
    local kind, guid, rest = line:match("^(%u) (%S+)(.*)$")
    if kind == "P" then
      local pos, ident = rest:match("^ (%S+) ?(.*)$")
      if pos then where[guid] = { pos = pos, ident = ident } end
    elseif kind then
      refs[#refs + 1] = { kind = kind, guid = guid, rest = rest }
    end
  end
  local function present(g) return L.track_pos[g] or L.fx[g] end

  local used = {}
  for _, r in ipairs(refs) do
    if present(r.guid) then used[r.guid] = true end
  end
  local out = {}
  for _, r in ipairs(refs) do
    local g, w = r.guid, where[r.guid]
    if is_copy and not present(g) and w then
      local target
      if r.kind == "T" then
        target = L.track_at[tonumber(w.pos)]
      elseif r.kind == "F" then
        local d = L.fx_at[w.pos]
        target = d and ident_key(d.ident) == ident_key(w.ident) and d.guid
      end
      if target and not used[target] then used[target], g = true, target end
    end
    out[#out + 1] = r.kind .. " " .. g .. r.rest
    if r.kind == "T" and L.track_pos[g] then
      out[#out + 1] = p_track(g, L.track_pos[g])
    elseif r.kind == "F" and L.fx[g] then
      out[#out + 1] = p_fx(g, L.fx[g].pos, L.fx[g].ident)
    elseif g == r.guid and w then -- not in this rig: keep what was recorded
      out[#out + 1] = r.kind == "T" and p_track(g, w.pos) or p_fx(g, w.pos, w.ident)
    end
  end
  return table.concat(out, "\n")
end

local function rebind(proj, i)
  local L
  local own = reaper.GetTrackGUID(i.tr)
  for s = 0, NSCENES - 1 do
    local data = iget(i, "scene" .. s)
    if data ~= "" then
      L = L or rig_layout(proj, i)
      local rebound = rebind_scene(data, L, own)
      if rebound ~= data then iset(i, "scene" .. s, rebound) end
    end
  end
end

-- the rig's tracks and FX in order: changes when anything is added, removed
-- or moved
local function layout_sig(proj, i)
  local t = {}
  for _, tr in ipairs(scope_tracks(proj, i.tr)) do
    t[#t + 1] = reaper.GetTrackGUID(tr)
    for f = 0, reaper.TrackFX_GetCount(tr) - 1 do t[#t + 1] = reaper.TrackFX_GetFXGUID(tr, f) end
    t[#t + 1] = "|"
  end
  return table.concat(t)
end

---------------------------------------------------------------------------
-- instances
--
-- Each Rig Scenes found in the project is an instance:
--   guid, id      FX GUID (and without braces, for keys of older versions)
--   tr, fx        where it is
--   slot, key     its gmem block, and a random key that proves a plugin owns
--                 that block; both are written into the plugin's hidden sliders
--   scene         scene the rig currently holds; nil = adopt on next cycle
--   status        ST_*
--   tracks, first, last   its rig (tracks and 1-based track range)
--   shown         what the JSFX was last told (scenes with data, names)

local insts, slots, order = {}, {}, {}
local published_cc       -- project change count when scenes and names were last published

-- tell the JSFX which scenes have data and their names, when that changed
-- (also after an undo/redo changed the track)
local function publish_state(i, force)
  local has, names = {}, {}
  for s = 0, NSCENES - 1 do
    has[s + 1] = iget(i, "scene" .. s) ~= "" and "1" or "0"
    names[s + 1] = clean_name(iget(i, "name" .. s))
  end
  local shown = table.concat(has) .. "|" .. table.concat(names, "|")
  if shown == i.shown and not force then return end
  i.shown = shown
  local b = slot_base(i.slot)
  for s = 0, NSCENES - 1 do
    local sb, n = b, s
    if s >= BLOCK_SCENES then sb, n = MORE_BASE + i.slot * SLOT_SIZE, s - BLOCK_SCENES end
    reaper.gmem_write(sb + S.HAS_DATA + n, has[s + 1] == "1" and 1 or 0)
    gmem_write_str(sb + S.NAMES + n * NAME_LEN, NAME_LEN, names[s + 1])
  end
  reaper.gmem_write(b + S.NAMES_VER, reaper.gmem_read(b + S.NAMES_VER) + 1)
end

local function publish_report(i, scene, gone, new, changed)
  local b = slot_base(i.slot)
  reaper.gmem_write(b + S.REP_GONE, gone)
  reaper.gmem_write(b + S.REP_NEW, new)
  reaper.gmem_write(b + S.REP_CHANGED, changed)
  reaper.gmem_write(b + S.REP_SCENE, scene)
end

local function release(i)
  if i.slot and slots[i.slot] == i then
    slots[i.slot] = nil
    local b = slot_base(i.slot)
    reaper.gmem_write(b + S.KEY, 0)
    reaper.gmem_write(b + S.STATUS, ST_DETACHED)
  end
  i.slot = nil
end

local function track_has_controller(tr)
  for f = 0, reaper.TrackFX_GetCount(tr) - 1 do
    if is_controller_ident(fx_ident(tr, f)) then return true end
  end
  for f = 0, reaper.TrackFX_GetRecCount(tr) - 1 do
    if is_controller_ident(fx_ident(tr, 0x1000000 + f)) then return true end
  end
  return false
end

-- a Rig Scenes moved to another track takes its scenes along
local function carry_data(from, to)
  if tget(to, MARK) ~= "" or tget(from, MARK) == "" or track_has_controller(from) then return end
  for _, k in ipairs(KEYS) do
    local v = tget(from, k)
    if v ~= "" then tset(to, k, v); tset(from, k, "") end
  end
  tset(to, MARK, "1"); tset(from, MARK, "")
end

---------------------------------------------------------------------------
-- scenes stored by older versions, in the project (ext-state "RigScenes"):
-- keyed by the plugin's FX GUID, or before that unprefixed (one rig only).
-- Moved onto the rig's track unless the track already has scenes.

local function migrate(proj, i, n_instances)
  if tget(i.tr, MARK) ~= "" then return end
  local moved = false
  for _, k in ipairs(KEYS) do
    local v = get_ext(proj, i.id .. "_" .. k)
    if v ~= "" then iset(i, k, v); moved = true end
  end
  if moved then
    for _, k in ipairs(KEYS) do reaper.SetProjExtState(proj, EXT, i.id .. "_" .. k, "") end
    reaper.MarkProjectDirty(proj)
    return
  end

  local any, owner = false, nil
  for _, k in ipairs(KEYS) do
    if get_ext(proj, k) ~= "" then any = true; break end
  end
  if not any then return end
  for s = 0, NSCENES - 1 do
    owner = get_ext(proj, "scene" .. s):match("^T (%S+)")
    if owner then break end
  end
  if owner then
    if owner ~= reaper.GetTrackGUID(i.tr) then return end
  elseif n_instances ~= 1 then
    return -- names only, and no way to tell whose: leave them
  end
  for _, k in ipairs(KEYS) do
    local v = get_ext(proj, k)
    if v ~= "" then iset(i, k, v) end
    reaper.SetProjExtState(proj, EXT, k, "")
  end
  reaper.MarkProjectDirty(proj)
end

---------------------------------------------------------------------------
-- leftovers
--
-- Scenes on a track that no longer has a Rig Scenes are taken off it, so they
-- don't linger in saved files. A copy stays in memory while the engine runs:
-- when a Rig Scenes is back on that track (undo, or added again), so are its
-- scenes. A track that still holds a Rig Scenes anywhere (input FX, frozen,
-- inside a container) keeps them; that is checked before anything is taken off.

local SWEEP_EVERY  = 10  -- seconds; also right after a plugin disappears
local KEEP_RECHECK = 30  -- seconds before such a track is looked at again
local trash = {}         -- [track GUID] = { [key] = value }
local kept = {}          -- [track GUID] = time it was last found holding one
local lost = {}          -- [plugin GUID] = track GUID it vanished from
local sweep = { last = 0, due = true }

local function restore_from_trash(tr)
  local tg = reaper.GetTrackGUID(tr)
  local saved = trash[tg]
  if not saved then return end
  trash[tg] = nil
  if tget(tr, MARK) ~= "" then return end -- undo already brought them back
  for k, v in pairs(saved) do tset(tr, k, v) end
  tset(tr, MARK, "1")
end

-- a Rig Scenes cut and pasted onto another track: its scenes follow it, from
-- the old track, or from the copy kept once they were taken off it
local function follow_pasted(proj, from_tg, to)
  if tget(to, MARK) ~= "" then return end
  for t = 0, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, t)
    if reaper.GetTrackGUID(tr) == from_tg and tget(tr, MARK) ~= "" then carry_data(tr, to); return end
  end
  local saved = trash[from_tg]
  if not saved then return end
  trash[from_tg] = nil
  for k, v in pairs(saved) do tset(to, k, v) end
  tset(to, MARK, "1")
end

local function sweep_leftovers(proj, now)
  for t = 0, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, t)
    if tget(tr, MARK) ~= "" and not track_has_controller(tr) then
      local tg = reaper.GetTrackGUID(tr)
      if not (kept[tg] and now - kept[tg] < KEEP_RECHECK) then
        local ok, chunk = reaper.GetTrackStateChunk(tr, "", false)
        if ok and chunk:lower():find("rig_scenes.jsfx", 1, true) then
          kept[tg] = now
        else
          kept[tg] = nil
          local saved = {}
          for _, k in ipairs(KEYS) do
            local v = tget(tr, k)
            if v ~= "" then saved[k] = v end
          end
          trash[tg] = saved -- copy first...
          for k in pairs(saved) do tset(tr, k, "") end -- ...then remove
          tset(tr, MARK, "")
        end
      end
    end
  end
end

---------------------------------------------------------------------------
-- Copies of the plugin the engine can't use: on the master track, in input
-- or monitoring FX, or inside containers. They are found only so that they
-- don't go on using the slot and key of the plugin they were copied from.
local strays = {}

local function find_strays(proj)
  local out = {}
  local function visit(tr, f, usable)
    if not usable and is_controller_ident(fx_ident(tr, f)) then
      out[#out + 1] = { tr = tr, fx = f, guid = reaper.TrackFX_GetFXGUID(tr, f) }
    end
    for _, c in ipairs(container_items(tr, f)) do visit(tr, c, false) end
  end
  local function chains(tr, usable)
    for f = 0, reaper.TrackFX_GetCount(tr) - 1 do visit(tr, f, usable) end
    for f = 0, reaper.TrackFX_GetRecCount(tr) - 1 do visit(tr, 0x1000000 + f, false) end
  end
  for t = 0, reaper.CountTracks(proj) - 1 do chains(reaper.GetTrack(proj, t), true) end
  chains(reaper.GetMasterTrack(proj), false)
  return out
end

-- finds every Rig Scenes in the main FX chains, keeps instance state across scans
local function scan(proj, cc)
  local list, seen = {}, {}
  for t = 0, reaper.CountTracks(proj) - 1 do
    local tr = reaper.GetTrack(proj, t)
    for f = 0, reaper.TrackFX_GetCount(tr) - 1 do
      -- older versions of the JSFX lack the slot/key sliders: ignore until reloaded
      if is_controller_ident(fx_ident(tr, f)) and reaper.TrackFX_GetNumParams(tr, f) >= MIN_PARAMS then
        local guid = reaper.TrackFX_GetFXGUID(tr, f)
        local tg = reaper.GetTrackGUID(tr)
        local i = insts[guid]
        if not i then
          i = { guid = guid, id = (guid:gsub("[{}]", "")), fresh = true }
          insts[guid] = i
          local from = lost[guid]
          lost[guid] = nil
          if from and from ~= tg then follow_pasted(proj, from, tr) end
        elseif i.tr ~= tr then
          -- moved to another track, or the project was reloaded (revert):
          -- re-read its scenes and adopt the current sound
          if reaper.ValidatePtr2(proj, i.tr, "MediaTrack*") then carry_data(i.tr, tr) end
          i.republish, i.scene = true, nil
          i.go_down, i.go_slot, i.go = nil, nil, nil
        end
        i.tr, i.fx, i.tg = tr, f, tg
        restore_from_trash(tr)
        list[#list + 1] = i
        seen[guid] = true
      end
    end
  end
  for guid, i in pairs(insts) do
    if not seen[guid] then
      lost[guid] = i.tg
      release(i); insts[guid] = nil; sweep.due = true
    end
  end
  strays = find_strays(proj)
  local cc_moved = cc ~= published_cc -- stored scenes and names may have changed (undo/redo)
  published_cc = cc

  -- slots: an instance keeps its slot; a plugin gets back the slot saved in it
  -- when that is still free (first in track order wins, e.g. after duplicating
  -- a rig); others get the lowest free slot and a new key
  for _, i in ipairs(list) do
    if not i.slot then
      local want = param_int(i.tr, i.fx, P_SLOT)
      if want >= 1 and want <= MAX_SLOTS and not slots[want] then
        local k = param_int(i.tr, i.fx, P_KEY)
        i.slot, slots[want], i.key = want, i, (k > 0 and k or nil)
      end
    end
  end
  for _, i in ipairs(list) do
    if not i.slot then
      for s = 1, MAX_SLOTS do
        if not slots[s] then i.slot, slots[s], i.key = s, i, nil; break end
      end
    end
    if i.slot then
      i.key = i.key or math.random(1, MAX_KEY)
      local attach = i.fresh or i.republish
      if i.fresh then migrate(proj, i, #list) end
      local sig = layout_sig(proj, i)
      if attach or sig ~= i.layout then rebind(proj, i) end
      i.layout = sig
      if attach or cc_moved then publish_state(i, attach) end
      if attach then
        i.fresh, i.republish = false, false
        publish_report(i, -1, 0, 0, 0)
      end
    end
  end
  order = list

  local now = reaper.time_precise()
  if sweep.due or now - sweep.last > SWEEP_EVERY then
    sweep.due, sweep.last = false, now
    sweep_leftovers(proj, now)
  end
end

local function inst_valid(proj, i)
  return reaper.ValidatePtr2(proj, i.tr, "MediaTrack*")
    and i.fx < reaper.TrackFX_GetCount(i.tr)
    and reaper.TrackFX_GetFXGUID(i.tr, i.fx) == i.guid
end

-- Keep each plugin's hidden slot/key sliders in step with the engine.
-- Writing them is an undo point in REAPER, so:
--  * when undo/redo put the sliders on a slot that is free (or already this
--    plugin's), take that over instead of writing;
--  * a write that is still needed while REAPER can redo must come from
--    undo/redo itself (any new edit clears redo). Writing then would recreate
--    the very point the user just undid and throw away the redo list, so undo
--    could never get past it. Hold the plugin instead - and the rig whose slot
--    and key its sliders carry, as both plugins would share one block - until
--    the user redoes or makes an edit.
--  * all writes of a cycle are one undo point with a clear name.
-- Copies the engine can't use (strays, and plugins past the slot limit) get
-- their slot and key cleared when they carry a registered plugin's: they
-- would show its scenes and send requests in its name.
local function sync_plugins(proj)
  local writes = {}
  local function clear_if_borrowed(tr, fx, i)
    if reaper.TrackFX_GetOffline(tr, fx) or reaper.TrackFX_GetNumParams(tr, fx) < MIN_PARAMS then return end
    local ps, pk = param_int(tr, fx, P_SLOT), param_int(tr, fx, P_KEY)
    local o = slots[ps]
    if o and o ~= i and o.key == pk then
      writes[#writes + 1] = { tr = tr, fx = fx, ps = ps, pk = pk, slot = 0, key = 0 }
    end
  end
  for _, i in ipairs(order) do
    i.hold = false
    if i.valid and i.slot and not reaper.TrackFX_GetOffline(i.tr, i.fx) then
      local ps, pk = param_int(i.tr, i.fx, P_SLOT), param_int(i.tr, i.fx, P_KEY)
      if ps ~= i.slot or pk ~= i.key then
        if ps >= 1 and ps <= MAX_SLOTS and pk > 0 and (slots[ps] == nil or slots[ps] == i) then
          if ps ~= i.slot then
            release(i)
            i.slot, slots[ps] = ps, i
            publish_state(i, true)
            publish_report(i, -1, 0, 0, 0)
          end
          i.key = pk
        else
          writes[#writes + 1] = { i = i, tr = i.tr, fx = i.fx, ps = ps, pk = pk, slot = i.slot, key = i.key }
        end
      end
    elseif i.valid and not i.slot then
      clear_if_borrowed(i.tr, i.fx, i)
    end
  end
  for _, x in ipairs(strays) do
    if reaper.ValidatePtr2(proj, x.tr, "MediaTrack*") and reaper.TrackFX_GetFXGUID(x.tr, x.fx) == x.guid then
      clear_if_borrowed(x.tr, x.fx, nil)
    end
  end
  if #writes == 0 then return end
  if reaper.Undo_CanRedo2(proj) then
    for _, w in ipairs(writes) do
      if w.i then w.i.hold = true end
      local o = slots[w.ps]
      if o and o ~= w.i and o.key == w.pk then o.hold = true end
    end
    return
  end
  reaper.Undo_BeginBlock2(proj)
  for _, w in ipairs(writes) do
    if w.ps ~= w.slot then reaper.TrackFX_SetParam(w.tr, w.fx, P_SLOT, w.slot) end
    if w.pk ~= w.key then reaper.TrackFX_SetParam(w.tr, w.fx, P_KEY, w.key) end
  end
  reaper.Undo_EndBlock2(proj, "Rig Scenes: register plugin", UNDO_FX)
end

local function set_active(i, s)
  if iget(i, "active") ~= tostring(s) then iset(i, "active", tostring(s)) end
end

-- scene 2 "Lead" (the name only when renamed; the defaults live in the JSFX)
local function scene_label(i, s)
  local name = iget(i, "name" .. s)
  return ("scene %d%s"):format(s + 1, name ~= "" and (' "%s"'):format(name) or "")
end

-- how many "Go to scene" parameters the loaded version of the plugin has
local function go_count(i)
  local n = reaper.TrackFX_GetNumParams(i.tr, i.fx) - 3 - P_GO -- 3 REAPER pseudo-params
  return n >= NSCENES and NSCENES or n >= 8 and 8 or 0
end

-- One undo point per recall, opened only when something actually changes:
-- left to REAPER, the parameter writes would become one "Edit FX parameter"
-- point per plugin, and undoing one of them would restore just that plugin.
-- The active scene is part of it even when the sound already matches: undo
-- must bring back the slider and the active scene together (follow_scene
-- relies on that to tell undo/redo from a switch).
-- move_slider: the switch came from a "Go to scene" parameter, so the Scene
-- slider has to follow. Pressed "Go to scene" parameters are put back to 0, so
-- that undo points don't hold a pressed one.
local function recall(proj, i, s, move_slider)
  local data = iget(i, "scene" .. s)
  local gone, new, changed = 0, 0, 0
  local open = false
  local function before_write()
    if open then return end
    reaper.Undo_BeginBlock2(proj)
    open = true
    if move_slider then reaper.TrackFX_SetParam(i.tr, i.fx, P_SCENE, s) end
    for n = 0, go_count(i) - 1 do
      if reaper.TrackFX_GetParam(i.tr, i.fx, P_GO + n) > 0 then
        reaper.TrackFX_SetParam(i.tr, i.fx, P_GO + n, 0)
      end
    end
  end
  if move_slider then before_write() end
  local ok, err = true, nil
  if data ~= "" then
    ok, err = pcall(function() gone, new, changed = apply(proj, i.tr, i.guid, data, before_write) end)
  end
  if iget(i, "active") ~= tostring(s) then before_write(); iset(i, "active", tostring(s)) end
  if open then
    reaper.Undo_EndBlock2(proj, "Rig Scenes: recall " .. scene_label(i, s), UNDO_FX + UNDO_TRACKCFG)
  end
  if not ok then error(err, 0) end
  publish_report(i, s, gone, new, changed)
end

-- what a plugin can do now; reads its Scene slider into i.scene_now
local function instance_status(i)
  i.scene_now = nil
  if not (i.valid and i.slot) or reaper.TrackFX_GetOffline(i.tr, i.fx) then return ST_DETACHED end
  if i.nested then return ST_NESTED end -- i.scene is kept: a change is applied once resolved
  if i.hold then return ST_HOLD end     -- same
  i.scene_now = math.max(0, math.min(NSCENES - 1, param_int(i.tr, i.fx, P_SCENE)))
  if automation_writing(i.tracks) then return ST_PAUSED end
  return ST_OK
end

-- makes the rig follow its Scene slider (status ST_OK only)
local function follow_scene(proj, i)
  local s = i.scene_now
  if i.scene == nil then
    -- (re)attached: if the slider moved while the engine was off, catch up;
    -- otherwise adopt the current sound as is
    i.scene = s
    local active = tonumber(iget(i, "active"))
    if active and active ~= s and iget(i, "scene" .. s) ~= "" then
      recall(proj, i, s)
    else
      set_active(i, s)
    end
  elseif s ~= i.scene then
    i.scene = s -- set first: an error during recall must not retry it every cycle
    -- A recall stores the active scene inside its undo point, so undo/redo
    -- moves the Scene slider and the stored active scene together. When they
    -- already agree, the rig was put back as it was (perhaps with tweaks made
    -- after that recall): keep its sound, and leave the undo history alone. A
    -- click, footswitch or automation moves only the slider: recall.
    if iget(i, "active") ~= tostring(s) then recall(proj, i, s) end
  end
end

-- The scene a "Go to scene" parameter was just pressed for, or nil. The JSFX
-- latches presses, as a tap can be shorter than an engine cycle; the parameters
-- are read as well because JSFX code doesn't run while the audio device is
-- closed. What is found on the first look is not a press.
local function pressed_scene(i)
  local count = i.valid and i.slot and not reaper.TrackFX_GetOffline(i.tr, i.fx) and go_count(i) or 0
  if count == 0 then
    i.go_down, i.go_slot = nil, nil
    return nil
  end
  local target
  local down = {}
  for n = 0, count - 1 do
    down[n] = reaper.TrackFX_GetParam(i.tr, i.fx, P_GO + n) > 0 -- any value: pads send their velocity
    if down[n] and i.go_down and not i.go_down[n] then target = n end
  end
  i.go_down = down
  local b = slot_base(i.slot)
  local seq = reaper.gmem_read(b + S.GO_SEQ)
  if i.go_slot == i.slot and seq ~= i.go_seq then
    local s = math.floor(reaper.gmem_read(b + S.GO_SCN))
    if s >= 0 and s < NSCENES then target = s end
  end
  i.go_slot, i.go_seq = i.slot, seq
  return target
end

local st = { proj = nil, fn = nil, last_scan = 0, last_cc = nil, seq = 0, waiting = false, undo_until = 0 }

-- Notices undo and redo by what REAPER offers to undo and redo next. The JSFX
-- may latch a restored parameter a little later, hence the short window.
local function watch_undo(proj)
  local u, r = reaper.Undo_CanUndo2(proj), reaper.Undo_CanRedo2(proj)
  if (r and (r ~= st.redo or u ~= st.undo)) or (not r and st.redo and u == st.redo) then
    st.undo_until = reaper.time_precise() + 0.25
  end
end
local function note_undo(proj)
  st.undo, st.redo = reaper.Undo_CanUndo2(proj), reaper.Undo_CanRedo2(proj)
end

-- Switches to the scene a footswitch asked for. While recall is paused the
-- press is kept (the last one wins) and dropped if the Scene slider moves.
local function follow_pedal(proj, i)
  local target = pressed_scene(i)
  -- undo/redo can bring back a pressed parameter: that is not a press
  if reaper.time_precise() < st.undo_until then target = nil end
  if i.status ~= ST_OK and i.status ~= ST_PAUSED then i.go = nil; return end
  if target then i.go = { scene = target, from = i.scene_now } end
  if i.go and i.go.from ~= i.scene_now then i.go = nil end
  if not i.go or i.status ~= ST_OK then return end
  local s = i.go.scene
  i.go = nil
  if s ~= i.scene_now then
    i.scene, i.scene_now = s, s
    recall(proj, i, s, true)
  end
end

-- Opens REAPER's MIDI learn window for "Go to scene <target>". It works on the
-- last touched parameter; the JSFX has just touched it, but never open it for
-- another one. REAPER may take a moment to register the touch: returns nil
-- (ask again next cycle) until learn_until.
local learn_until
local function open_learn(i, target)
  if i.status ~= ST_OK or target >= go_count(i) then return -1 end
  local ok, tnum, fx, param = reaper.GetLastTouchedFX()
  local track = math.floor(reaper.GetMediaTrackInfo_Value(i.tr, "IP_TRACKNUMBER"))
  if not (ok and tnum == track and fx == i.fx and param == P_GO + target) then
    local now = reaper.time_precise()
    learn_until = learn_until or now + 0.5
    if now < learn_until then return nil end
    learn_until = nil
    return -1
  end
  learn_until = nil
  reaper.gmem_write(G.BUSY, 1) -- modal, like the rename dialog
  local ran, err = pcall(reaper.Main_OnCommand, CMD_LEARN, 0)
  reaper.gmem_write(G.BUSY, 0)
  if not ran then error(err, 0) end
  return 0
end

-- asks for a new name; nil = cancelled or nothing changed, "" = back to default
local function ask_name(i, target)
  local current = gmem_read_str(G.REQ_STR, NAME_LEN)
  -- the dialog is modal and pauses every defer script: tell the JSFX
  reaper.gmem_write(G.BUSY, 1)
  local ok, retval, name = pcall(reaper.GetUserInputs, ("Rename scene %d"):format(target + 1), 1,
    "Name (empty = default):,extrawidth=150,separator=\n", current)
  reaper.gmem_write(G.BUSY, 0)
  if not ok then error(retval, 0) end
  if not retval then return nil end
  name = clean_name(name)
  local stored = iget(i, "name" .. target)
  if name == stored or (stored == "" and name == current) then return nil end
  return name
end

-- returns 1 = done, 0 = nothing changed, -1 = rejected, nil = not yet: call
-- again next cycle
local function handle_request(proj, i)
  local op = math.floor(reaper.gmem_read(G.REQ_OP))
  local target = math.floor(reaper.gmem_read(G.REQ_SCN))
  if target < 0 or target >= NSCENES then return -1 end
  if op == OP_LEARN then return open_learn(i, target) end
  local label = scene_label(i, target)
  local key, value, what
  if op == OP_SAVE then
    if target == i.scene_now and i.scene ~= nil and target ~= i.scene then
      -- the slider has moved to this scene, but the rig still holds the
      -- previous scene's sound: switch first, or refuse while recall is paused
      if i.status ~= ST_OK then return -1 end
      follow_scene(proj, i)
    end
    local key_s = "scene" .. target
    key, value, what = key_s, capture(proj, i.tr, i.guid, iget(i, key_s)), "save " .. label
  elseif op == OP_CLEAR then
    if iget(i, "scene" .. target) == "" then return 0 end
    key, value, what = "scene" .. target, "", "clear " .. label
  elseif op == OP_RENAME then
    local new_name = ask_name(i, target)
    if not new_name then return 0 end
    key, value = "name" .. target, new_name
    what = ("rename scene %d to %s"):format(target + 1, new_name ~= "" and ('"%s"'):format(new_name) or "default")
  else
    return -1
  end

  reaper.Undo_BeginBlock2(proj)
  iset(i, key, value)
  reaper.Undo_EndBlock2(proj, "Rig Scenes: " .. what, UNDO_TRACKCFG)
  if op ~= OP_RENAME and target == i.scene_now then publish_report(i, target, 0, 0, 0) end
  publish_state(i)
  return 1
end

---------------------------------------------------------------------------
-- engine cycle

local function cycle()
  local proj, fn = reaper.EnumProjects(-1)
  if proj ~= st.proj or fn ~= st.fn then -- other tab, or another project opened in this tab
    st.proj, st.fn = proj, fn
    for _, i in pairs(insts) do release(i) end
    insts, slots, order = {}, {}, {}
    sweep.due, kept, lost, strays = true, {}, {}, {}
    published_cc = nil
    st.last_scan = 0
    pseudo_cache = {}
    note_undo(proj)
  end
  watch_undo(proj)

  -- find instances: fast when one was lost, periodic to notice added/removed ones
  local now = reaper.time_precise()
  local cc = reaper.GetProjectStateChangeCount(proj)
  local all_valid = true
  for _, i in ipairs(order) do
    i.valid = inst_valid(proj, i)
    all_valid = all_valid and i.valid
  end
  if (not all_valid and now - st.last_scan > 0.1)
      or (cc ~= st.last_cc and now - st.last_scan > 0.5)
      or now - st.last_scan > 2 then
    st.last_scan, st.last_cc = now, cc
    scan(proj, cc)
    for _, i in ipairs(order) do i.valid = inst_valid(proj, i) end
  end

  -- rigs and overlap: a Rig Scenes inside another one's rig disables both
  for _, i in ipairs(order) do
    i.nested = false
    if i.valid then
      i.tracks = scope_tracks(proj, i.tr)
      i.first = math.floor(reaper.GetMediaTrackInfo_Value(i.tr, "IP_TRACKNUMBER"))
      i.last = i.first + #i.tracks - 1
    end
  end
  for a = 1, #order do
    local A = order[a]
    for b = a + 1, #order do
      local B = order[b]
      if A.valid and B.valid and A.first <= B.last and B.first <= A.last then
        A.nested, B.nested = true, true
      end
    end
  end

  sync_plugins(proj)
  for _, i in ipairs(order) do
    i.status = instance_status(i)
    if i.slot then
      local b = slot_base(i.slot)
      reaper.gmem_write(b + S.KEY, i.key)
      reaper.gmem_write(b + S.STATUS, i.status)
    end
  end

  -- requests from the JSFX: always acknowledged, never dropped silently.
  -- Handled before scene changes: a SAVE clicked just before a footswitch
  -- or automation moved the slider stores the sound it was clicked on.
  local seq = reaper.gmem_read(G.REQ_SEQ)
  if seq ~= st.seq then learn_until = nil end
  if seq ~= st.seq or st.waiting then
    st.seq, st.waiting = seq, false
    local result = -1
    local i = slots[math.floor(reaper.gmem_read(G.REQ_SLOT))]
    if i and i.key == math.floor(reaper.gmem_read(G.REQ_KEY))
        and (i.status == ST_OK or i.status == ST_PAUSED) then
      result = handle_request(proj, i)
    end
    if result then
      reaper.gmem_write(G.ACK_RESULT, result)
      reaper.gmem_write(G.ACK_SEQ, seq)
    else
      st.waiting = true -- still unanswered: ask again next cycle
    end
  end

  for _, i in ipairs(order) do
    follow_pedal(proj, i)
    if i.status == ST_OK then follow_scene(proj, i) end
    if i.slot then reaper.gmem_write(slot_base(i.slot) + S.LOADED, i.scene or -1) end
  end
  note_undo(proj)
end

---------------------------------------------------------------------------
-- main loop

reaper.gmem_attach(NS)
local my_id = reaper.time_precise() + math.random()
reaper.gmem_write(G.ENGINE_ID, my_id)
reaper.gmem_write(G.SCENES, NSCENES)
reaper.gmem_write(G.BUSY, 0)
for s = 1, MAX_SLOTS do -- forget blocks of a previous run
  reaper.gmem_write(slot_base(s) + S.KEY, 0)
  reaper.gmem_write(slot_base(s) + S.STATUS, ST_DETACHED)
end
st.seq = reaper.gmem_read(G.REQ_SEQ)  -- ignore requests made before we started...
reaper.gmem_write(G.ACK_RESULT, -1)
reaper.gmem_write(G.ACK_SEQ, st.seq)  -- ...but release a JSFX waiting on one

local heartbeat, last_err, error_until = 0, nil, 0

local function traceback(e)
  return (debug and debug.traceback) and debug.traceback(tostring(e), 2) or tostring(e)
end

local function loop()
  if reaper.gmem_read(G.ENGINE_ID) ~= my_id then return end -- a newer engine took over

  local ok, err = xpcall(cycle, traceback)
  if not ok then
    if err ~= last_err then
      reaper.ShowConsoleMsg("Rig Scenes engine error (it keeps running):\n" .. err .. "\n\n")
      last_err = err
    end
    error_until = reaper.time_precise() + 5
    st.last_scan = 0 -- rescan on the next cycle
    reaper.gmem_write(G.BUSY, 0)
    st.waiting = false
    if reaper.gmem_read(G.ACK_SEQ) ~= st.seq then -- don't leave a request hanging
      reaper.gmem_write(G.ACK_RESULT, -1)
      reaper.gmem_write(G.ACK_SEQ, st.seq)
    end
  end
  if reaper.time_precise() < error_until then
    for s in pairs(slots) do reaper.gmem_write(slot_base(s) + S.STATUS, ST_ERROR) end
  end

  heartbeat = heartbeat + 1
  reaper.gmem_write(G.HEARTBEAT, heartbeat)
  reaper.defer(loop)
end

if reaper.set_action_options then
  reaper.set_action_options(1 | 4) -- re-run stops it; show as "on" in the action list
end
reaper.atexit(function()
  if reaper.gmem_read(G.ENGINE_ID) == my_id then
    reaper.gmem_write(G.BUSY, 0)
    reaper.gmem_write(G.HEARTBEAT, 0) -- stopped: the plugins show it at once
  end
  if reaper.set_action_options then reaper.set_action_options(8) end
end)

loop()
