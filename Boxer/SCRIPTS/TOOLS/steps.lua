-- toolName = TNS|Steps|TNE
--
-- steps.lua -- stepped excitation for multirotor system identification.
-- RadioMaster Boxer / EdgeTX 2.12.2 (Lua 5.3) / Betaflight / AETR.
--
-- A 6-position selector chooses the test:
--
--   pos 1-3  ROLL / PITCH / YAW -- ladder of 10 step cycles, ADDITIVE to stick
--              cycle n:  +An | 0 | -An for 2Tn | 0 | +An   then gap G
--              a 1-2-1 doublet: nets to zero tilt AND zero translation
--              An = n * 10 %,  Tn shortens 0.50s -> 0.10s,  27.0s total
--   pos 4    THROTTLE -- single ramp 20% -> 100% over 2.0s, ABSOLUTE
--   pos 5-6  unassigned; the trigger is refused
--
-- THIS SCRIPT COMMANDS NOTHING ON ITS OWN. It writes global variables that go
-- nowhere until the model carries the mixer lines in docs/model-setup.md.
--
-- Two different mixer semantics, and the difference matters:
--
--   ROLL/PITCH/YAW   ADD lines.     GV = 0 contributes nothing, so a dead
--                                   script fails safe to the pilot on its own.
--   THROTTLE         REPLACE line.  There is NO neutral GV value -- every
--                                   value is a commanded throttle. A dead
--                                   script leaves throttle held at the stale
--                                   value until the trigger is dropped.
--
-- So for throttle the trigger switch is the only thing between a script fault
-- and a stuck throttle. See FSD R-02. Never remove the mixer gates.
--
-- Sources are editable in SETUP (ENTER from the main page) and persist to
-- steps.cfg. Because the trigger is also baked into the mixer gates, changing
-- it here desynchronises the script from the model -- which is why the script
-- reads the actual mixer lines back and checks them (FR-53).
--
-- Requirements: see FSD.md. IDs are cited inline where they are satisfied.

---------------------------------------------------------------------------
-- CONFIGURATION (CR-01, CR-03, CR-07)
---------------------------------------------------------------------------

local cfg = {
  -- Test selector: the Boxer's 6-position switch.
  --
  -- "6P" -- CAPITALISATION IS SIGNIFICANT. getFieldInfo() will not match "6p".
  --
  -- Requires radio-side setup before this resolves at all: the switch must be
  -- declared as a MULTIPOS in SYS > Hardware, then CALIBRATED along with the
  -- sticks and pots. See docs/model-setup.md section 0.
  selectorSource    = "6P",
  selectorPositions = 6,     -- MUST match the physical control (see note)

  -- Written UPPERCASE throughout, matching how EdgeTX labels controls on
  -- screen. resolve() handles the firmware's own inconsistency -- switches
  -- need lowercase internally, the multipos needs "6P" exactly.
  triggerSource     = "SC",  -- 3-pos switch: 3rd position = +100% -> fires
  triggerPct        = 75,    -- fire threshold, percent of full travel (FR-15)

  -- Attitude ladder (positions 1-3)
  stepTicks    = 50,       -- T on cycle 1, 10ms ticks. 50 = 0.5 s  (FR-24)
  stepMinTicks = 10,       -- T on the last cycle. 10 = 0.1 s      (FR-24a)
  gapTicks     = 100,      -- G, between cycles only. 100 = 1.0 s  (FR-23)
  cycles       = 10,       -- FR-22
  amplStepPct  = 10,       -- amplitude increment per cycle, percent (FR-40)

  -- Throttle ramp (position 4). Percentages are THROTTLE percent, where
  -- 0 = idle and 100 = full -- not channel percent. See gvFromThrottle().
  rampFromPct  = 20,       -- FR-45
  rampToPct    = 100,
  rampTicks    = 200,      -- 2.0 s

  -- Stick movement that ABORTS a run, as a percentage of full travel, measured
  -- from where the stick sat at the trigger edge (FR-46). Raised from ~5% to
  -- 20% after simulator testing: small corrections were cancelling runs
  -- constantly, and a test that keeps aborting teaches the pilot to fight it.
  -- Adjustable in SETUP (FR-59); the trigger remains the primary abort and is
  -- unaffected by this.
  abortPct     = 20,

  markerGv     = 4,        -- GV5, 0-based. GV4 is throttle.
                           -- FSD TBD-07 open; set to nil to disable.
}

-- selectorPositions is a safety setting, not cosmetic. The bands are derived
-- from it, so a mismatch silently remaps the tests. With a 3-position switch
-- wrongly left at 6, the centre detent reads as position 4 -- the THROTTLE
-- ramp. Set it to 3 and positions 4-6 become physically unreachable. SETUP
-- edits it next to the selector for exactly this reason (FR-50).

local CFG_PATH = "/SCRIPTS/TOOLS/steps.cfg"

-- The shipped defaults. steps.cfg is only written once something differs from
-- these, so a stock setup leaves no file on the card (FR-56a).
local DEFAULTS = {
  selectorSource    = "6P",
  selectorPositions = 6,
  triggerSource     = "SC",
  triggerPct        = 75,
  abortPct          = 20,
}

-- Offered in SETUP. The docs do not enumerate source names -- they defer to a
-- per-radio lua_fields.txt -- so this is a curated list filtered through
-- getFieldInfo() at startup. Unknown names cost nothing: they return nil.
-- `pos` is the position count applied when that source is picked in SETUP, so
-- choosing a 3-position switch exposes three tests rather than leaving the
-- count at 6 and putting the THROTTLE ramp under a detent that reads as
-- position 4 (FR-50).
--
-- These are DEFAULTS, not facts: Lua cannot ask a switch how many detents it
-- has. The Boxer carries one 2-position and one 3-position switch per side and
-- which is which varies, so confirm with the live position readout on the
-- SETUP row and override if needed.
local SOURCES = {
  { name = "6P", pos = 6 },                       -- multipos, calibrated
  { name = "SA", pos = 3 }, { name = "SB", pos = 3 },
  { name = "SC", pos = 3 }, { name = "SD", pos = 3 },
  { name = "SE", pos = 2 }, { name = "SF", pos = 2 },
  { name = "SG", pos = 3 }, { name = "SH", pos = 2 },
  { name = "S1", pos = 6 }, { name = "S2", pos = 6 },   -- pots band freely
  { name = "LS", pos = 6 }, { name = "RS", pos = 6 },
}

---------------------------------------------------------------------------
-- HARD LIMITS (SR-04, SR-05)
--
-- Compile-time constants. Never derived from cfg, never widened at runtime.
---------------------------------------------------------------------------

local LIMIT = {
  amplPct     = 100,       -- ceiling on commanded attitude amplitude
  stepMin     = 10,        -- 0.1 s
  stepMax     = 200,       -- 2.0 s
  gapMin      = 0,
  gapMax      = 500,       -- 5.0 s
  cyclesMax   = 10,
  runTicks    = 6000,      -- 60 s hard stop on any run
  thrMinPct   = 0,         -- throttle ramp bounds, throttle percent
  thrMaxPct   = 100,
  rampMin     = 20,        -- 0.2 s
  rampMax     = 600,       -- 6.0 s
  posMin      = 2,         -- a 2-position switch exposes ROLL and PITCH only
  posMax      = 6,
  trigPctMin  = 25,        -- below this, noise or a mid detent could fire
  trigPctMax  = 95,        -- above this, switch travel may never reach it
  abortPctMin = 5,
  abortPctMax = 40,        -- beyond this the pilot's input is no longer a
                           -- reliable way to hand control back (SR-01)
}

-- The centre check that gates STARTING an attitude run (SR-13) is deliberately
-- NOT the abort threshold, even though one value used to serve both. Abort
-- wants to be generous so corrections do not cancel a run; the centre check
-- wants to stay tight, because starting with the stick displaced is what makes
-- the +A and -A halves clip asymmetrically at high amplitude and corrupts the
-- identification. Raising one must not loosen the other.
local CENTRE_TOL_PCT = 5

local function pctToCounts(p)
  return math.floor(p * 1024 / 100 + 0.5)
end

-- Trigger thresholds on the -1024..1024 scale, derived from cfg.triggerPct
-- (FR-15, FR-18). At the 75% default these are 768 and 640, matching the
-- fixed constants they replaced.
--
-- Abort is prompt at the fire threshold; re-arming additionally requires a
-- drop below the lower one, so chatter about the edge cannot re-fire a run.
local trigFire, trigRearm = 768, 640

local function deriveThresholds()
  trigFire  = math.floor(cfg.triggerPct * 1024 / 100 + 0.5)
  trigRearm = math.max(64, math.min(trigFire - 128, trigFire - 16))
end

---------------------------------------------------------------------------
-- Test modes, by selector position (CR-04 -- data, not control flow)
--
-- `ch` is the 0-based mixer channel: AETR gives CH1 roll, CH2 pitch,
-- CH3 throttle, CH4 yaw -- so yaw is channel index 3 and throttle is 2.
---------------------------------------------------------------------------

local MULTIPLEX = { ADD = 0, MULTIPLY = 1, REPLACE = 2 }

local MODES = {
  { name = "ROLL",  kind = "ladder", gv = 0, ch = 0, stick = "ail", centred = true  },
  { name = "PITCH", kind = "ladder", gv = 1, ch = 1, stick = "ele", centred = true  },
  { name = "YAW",   kind = "ladder", gv = 2, ch = 3, stick = "rud", centred = true  },
  { name = "THR",   kind = "ramp",   gv = 3, ch = 2, stick = "thr", centred = false },
  { name = "-- 5",  kind = "none"                                                   },
  { name = "-- 6",  kind = "none"                                                   },
}

-- One step cycle is a 1-2-1 doublet: +A, then -A for TWICE as long, then +A
-- again (FR-21). A plain +A/-A pair returns the aircraft to its original
-- ATTITUDE but not its original POSITION -- the tilt stays positive
-- throughout, so it accelerates sideways the whole time and translates away.
-- Driving the tilt symmetrically negative makes the integral of tilt zero, so
-- lateral velocity is nulled and the aircraft ends where it started.
--
--   +A |‾‾|          |‾‾|
--    0 -+  +--+   +--+  +--
--   -A        |___|
--       T   T   2T   T   T          cycle = 6T
local PHASES = {
  { name = "POS",  sign =  1, dur = "step"  },  -- FR-21
  { name = "ZERO", sign =  0, dur = "step"  },
  { name = "NEG",  sign = -1, dur = "step2" },  -- twice the step duration
  { name = "ZERO", sign =  0, dur = "step"  },
  { name = "POS",  sign =  1, dur = "step"  },
  { name = "GAP",  sign =  0, dur = "gap"   },
}

local STATE = {
  IDLE     = "IDLE",       -- waiting for trigger to be released first (FR-19)
  READY    = "READY",      -- awaiting rising edge
  RUNNING  = "RUNNING",
  COMPLETE = "COMPLETE",
  ABORTED  = "ABORTED",
}

local PAGE = { MAIN = 1, SETUP = 2, DIAG = 3 }

---------------------------------------------------------------------------
-- Runtime state
---------------------------------------------------------------------------

local state       = STATE.IDLE
local fields      = {}     -- cached source ids (resolve once, not per cycle)
local fault       = nil    -- non-nil = unusable, refuse to command anything

local modeIdx     = 1      -- live selector reading
local runMode     = 1      -- latched at trigger edge (FR-14)
local cycle       = 0
local phaseIdx    = 1
local phaseStart  = 0
local runStart    = 0
local stickAtTrig = 0      -- reference for the abort deadband (FR-46)
local trigWasHigh = false
local abortInfo   = nil    -- {cycle, phase, why} at abort (FR-30)
local gvShadow    = {}

-- Lua heap in use, sampled every frame so the PEAK is captured during a run
-- rather than only while the DIAG page happens to be open. Peak is the number
-- that matters: EdgeTX publishes no heap limit, so headroom is unknown and the
-- only useful signal is whether peak grows as features are added (TBD-17).
local memNow, memPeak = 0, 0

local function sampleMemory()
  local ok, kb = pcall(collectgarbage, "count")
  if ok and type(kb) == "number" then
    memNow = kb
    if kb > memPeak then memPeak = kb end
  end
end

local page        = PAGE.MAIN
local cursor      = 1
local editing     = false
local cfgDirty    = false
local cfgSaved    = nil    -- nil nothing to store, true saved, false failed
local cfgFileExists = false
local available   = {}     -- source names that resolved on this radio
local mixReport   = nil    -- result of the mixer self-check (FR-53)

-- Event constants moved across EdgeTX versions; resolve defensively.
--
-- The sentinels are load-bearing. run() is called with event == nil on every
-- cycle where no key is pressed. If a constant were absent the chain would
-- yield nil, and `event == EVT_x` would be nil == nil -> true, firing that
-- action continuously. Distinct negative sentinels can never equal a real
-- event or nil, or each other.
local EVT_EXIT  = EVT_VIRTUAL_EXIT  or EVT_EXIT_BREAK  or -101
local EVT_ENTER = EVT_VIRTUAL_ENTER or EVT_ENTER_BREAK or -102
local EVT_NEXT  = EVT_VIRTUAL_NEXT  or EVT_ROT_RIGHT   or -103
local EVT_PREV  = EVT_VIRTUAL_PREV  or EVT_ROT_LEFT    or -104

-- PLAY_NOW means "play immediately"; flags = 0 means normal priority, which
-- QUEUES the tone behind any other radio audio. Confirmed present on 2.12.2
-- (screen reads "aud:now"), but the indicator is retained because the failure
-- it detects is silent. FR-37d.
local PLAY       = PLAY_NOW or 0
local AUDIO_MODE = (PLAY_NOW ~= nil) and "now" or "QUEUED"

local SCR_W = LCD_W or 128

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

-- NOTE ON STRINGS -- do not "tidy" these back.
--
-- EdgeTX's Lua does not register the string metatable, so method-call syntax
-- on a string fails at RUNTIME with "attempt to index a string value":
--
--     name:upper()          -- breaks on the radio
--     string.upper(name)    -- correct
--
-- It works fine in desktop Lua, so the mistake survives every desktop test and
-- only appears on the radio. Always call the library function. Harness
-- scenario Z lints this file for the method form.

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

-- EdgeTX matches source names case-sensitively, and the two families of source
-- disagree about which case they want:
--
--   switches   luaFindFieldByName() does `name[1] - 'a' + 'A'` internally, so
--              it REQUIRES lowercase: "sc" resolves, "SC" produces a garbage
--              character and fails.
--   others     matched with strcmp against the stored table entry, which for
--              the Boxer's multipos is literally "6P" -- uppercase.
--
-- Rather than make the user track that, try the name as given and then both
-- case variants. Config and GUI can then use one convention throughout.
local function resolve(name)
  if type(name) ~= "string" then return nil end
  local info = getFieldInfo(name)
  if info ~= nil then return info.id end
  info = getFieldInfo(string.lower(name))
  if info ~= nil then return info.id end
  info = getFieldInfo(string.upper(name))
  if info ~= nil then return info.id end
  return nil
end

local function read(id)
  if id == nil then return 0 end
  return getValue(id) or 0
end

-- Display form. Names are stored uppercase already; this normalises anything
-- loaded from an older steps.cfg that still holds lowercase.
local function srcLabel(name)
  if type(name) ~= "string" then return "-" end
  return string.upper(name)
end

-- playTone(frequency, duration, pause [, flags [, freqIncr]])
--   frequency  Hz, valid 150..15000
--   freqIncr   -127..127; pitch changes by freqIncr * 10 Hz every 10 ms
local function beep(freq, ms, incr)
  playTone(clamp(freq, 150, 15000), ms, 0, PLAY, incr)
end

-- Cue pitches for the ladder. Geometric, not linear: pitch perception is
-- logarithmic, so equal Hz steps shrink as they climb.
local CUE_LOW, CUE_HIGH = 400, 1600

local function cycleTone(n)
  if cfg.cycles <= 1 then return CUE_LOW end
  local ratio = (CUE_HIGH / CUE_LOW) ^ ((n - 1) / (cfg.cycles - 1))
  return math.floor(CUE_LOW * ratio + 0.5)
end

-- One cue per commanded deflection, at the instant it is commanded, so the
-- audio tracks what the aircraft is doing (FR-37a). The negative step sounds
-- a fourth below the positive, so direction is audible too.
local function phaseCue(p, n)
  if p.sign > 0 then
    beep(cycleTone(n), 60)
  elseif p.sign < 0 then
    beep(cycleTone(n) * 3 // 4, 60)
  end
end

-- All GV writes funnel through here: integers only, and only on change
-- (FR-32, NR-06 -- setGlobalVariable persists model settings).
local function setGv(index, value)
  if index == nil then return end
  value = clamp(math.floor(value), -1024, 1024)   -- FR-43, NR-10
  if gvShadow[index] ~= value then
    model.setGlobalVariable(index, 0, value)
    gvShadow[index] = value
  end
end

-- Throttle percent (0 = idle, 100 = full) to channel percent, which is what
-- the GV carries. Channel 0 is MID throttle, not idle -- so 20% throttle is
-- GV -60, NOT GV 20.
local function gvFromThrottle(thrPct)
  return clamp(thrPct, LIMIT.thrMinPct, LIMIT.thrMaxPct) * 2 - 100
end

local function commandAttitude(pct, idx)
  pct = clamp(math.floor(pct), -LIMIT.amplPct, LIMIT.amplPct)   -- SR-04
  for i = 1, #MODES do
    if MODES[i].kind == "ladder" then
      setGv(MODES[i].gv, (i == idx) and pct or 0)
    end
  end
end

-- Throttle GV mirrors the pilot's stick at all times except while a ramp is
-- running. Deliberately independent of the current selector position, so a
-- selector-change abort cannot leave a stale command in the GV (FR-47).
local THR_MODE = nil

local function mirrorThrottle()
  if THR_MODE == nil or fields.stick[THR_MODE] == nil then return end
  setGv(MODES[THR_MODE].gv, math.floor(read(fields.stick[THR_MODE]) / 10.24 + 0.5))
end

local function setMarker(idx, n)
  if cfg.markerGv == nil then return end
  local v = 0
  if idx and n and n > 0 then v = idx * 16 + n end
  setGv(cfg.markerGv, v)
end

local function neutralAll()                                     -- SR-08
  commandAttitude(0, 0)
  mirrorThrottle()
  setMarker(nil, nil)
end

---------------------------------------------------------------------------
-- Configuration validation, persistence
---------------------------------------------------------------------------

local function sanitiseConfig()                                 -- CR-02
  cfg.stepTicks    = clamp(math.floor(cfg.stepTicks), LIMIT.stepMin, LIMIT.stepMax)
  cfg.stepMinTicks = clamp(math.floor(cfg.stepMinTicks), LIMIT.stepMin, cfg.stepTicks)
  cfg.gapTicks     = clamp(math.floor(cfg.gapTicks), LIMIT.gapMin, LIMIT.gapMax)
  cfg.cycles       = clamp(math.floor(cfg.cycles), 1, LIMIT.cyclesMax)
  cfg.amplStepPct  = clamp(math.floor(cfg.amplStepPct), 1, LIMIT.amplPct)
  cfg.abortPct     = clamp(math.floor(cfg.abortPct),
                           LIMIT.abortPctMin, LIMIT.abortPctMax)
  cfg.rampFromPct  = clamp(math.floor(cfg.rampFromPct), LIMIT.thrMinPct, LIMIT.thrMaxPct)
  cfg.rampToPct    = clamp(math.floor(cfg.rampToPct), LIMIT.thrMinPct, LIMIT.thrMaxPct)
  cfg.rampTicks    = clamp(math.floor(cfg.rampTicks), LIMIT.rampMin, LIMIT.rampMax)
  cfg.selectorPositions =
    clamp(math.floor(cfg.selectorPositions), LIMIT.posMin, math.min(LIMIT.posMax, #MODES))
  cfg.triggerPct = clamp(math.floor(cfg.triggerPct), LIMIT.trigPctMin, LIMIT.trigPctMax)
  deriveThresholds()
end

-- How many tests the selector can actually reach. Positions beyond this are
-- not selectable, so they are not displayed, not mixer-checked and cannot
-- block anything -- a 3-position selector genuinely has no THROTTLE test
-- rather than one hidden behind an unreachable detent (FR-50a).
local function exposedModes()
  return clamp(cfg.selectorPositions, 1, #MODES)
end

local function atDefaults()
  return cfg.selectorSource    == DEFAULTS.selectorSource
     and cfg.selectorPositions == DEFAULTS.selectorPositions
     and cfg.triggerSource     == DEFAULTS.triggerSource
     and cfg.triggerPct        == DEFAULTS.triggerPct
     and cfg.abortPct          == DEFAULTS.abortPct
end

-- EdgeTX io is function-style: io.read(file, length), and "all" is not
-- supported. Everything here is wrapped -- a missing or corrupt file must
-- fall back to the defaults above, never fault the script.
local function loadConfig()
  pcall(function()
    local f = io.open(CFG_PATH, "r")
    if f == nil then return end
    local s = io.read(f, 200)
    io.close(f)
    if type(s) ~= "string" then return end
    cfgFileExists = true
    local sel = string.match(s, "sel=([%w_]+)")
    local pos = string.match(s, "pos=(%d+)")
    local trg = string.match(s, "trg=([%w_]+)")
    local thr = string.match(s, "thr=(%d+)")
    local abt = string.match(s, "abt=(%d+)")
    -- Normalise to the uppercase convention so a file written by an older
    -- build still compares equal to DEFAULTS (FR-56a) and displays correctly.
    if sel then cfg.selectorSource    = string.upper(sel) end
    if pos then cfg.selectorPositions = tonumber(pos) or cfg.selectorPositions end
    if trg then cfg.triggerSource     = string.upper(trg) end
    if thr then cfg.triggerPct        = tonumber(thr) or cfg.triggerPct end
    if abt then cfg.abortPct          = tonumber(abt) or cfg.abortPct end
  end)
end

-- Only write once something differs from the shipped defaults, so a stock
-- setup leaves no file behind (FR-56a). If a file already exists it is kept
-- up to date even when the settings return to default -- otherwise the stale
-- values in it would be reloaded on the next start.
local function saveConfig()
  if atDefaults() and not cfgFileExists then
    cfgSaved = nil
    return true
  end
  local written = false
  pcall(function()
    local f = io.open(CFG_PATH, "w")
    if f == nil then return end
    io.write(f, string.format("sel=%s\npos=%d\ntrg=%s\nthr=%d\nabt=%d\n",
      cfg.selectorSource, cfg.selectorPositions, cfg.triggerSource,
      cfg.triggerPct, cfg.abortPct))
    io.close(f)
    written = true
  end)
  cfgSaved = written
  if written then cfgFileExists = true end
  return written
end

---------------------------------------------------------------------------
-- Mixer self-check (FR-53)
--
-- The trigger and selector live in the script AND in the model's mixer gates.
-- Editing them here can desynchronise the two, and the mixer half is the half
-- SR-03 and R-02 depend on. So read the mixer back and check its structure.
--
-- What cannot be checked: mix.switch is a SWITCH index while getFieldInfo
-- returns a SOURCE index -- different namespaces, so "is this gate SC?" is not
-- answerable here. What can be checked is structure, which covers the
-- dangerous cases: a missing gate, the wrong multiplex, a ramp on abort, or
-- the throttle sharing the attitude gate instead of its own L1.
---------------------------------------------------------------------------

local function checkMixers()
  local rep = { available = false, mode = {}, note = nil }
  if model == nil or type(model.getMix) ~= "function" then
    rep.note = "getMix unavailable"
    return rep
  end

  local ok = pcall(function()
    for i = 1, exposedModes() do
      local m = MODES[i]
      if m.ch ~= nil then
        local e = { gated = 0, switch = nil, mux = nil, instant = true }
        local line = 0
        while line < 16 do
          local mix = model.getMix(m.ch, line)
          if mix == nil then break end
          if mix.switch ~= nil and mix.switch ~= 0 then
            e.gated  = e.gated + 1
            e.switch = mix.switch
            e.mux    = mix.multiplex
            -- SR-02: abort must cut, not fade
            if (mix.speedUp or 0) ~= 0 or (mix.speedDown or 0) ~= 0
               or (mix.delayUp or 0) ~= 0 or (mix.delayDown or 0) ~= 0 then
              e.instant = false
            end
          end
          line = line + 1
        end
        rep.mode[i] = e
      end
    end
    rep.available = true
  end)
  if not ok then rep.available = false; rep.note = "getMix failed" end
  return rep
end

-- Per-mode verdict. Returns true/false, plus a short reason when false.
local function mixVerdict(i)
  if i > exposedModes() then return nil, nil end       -- not selectable
  if mixReport == nil or not mixReport.available then return nil, "unchecked" end
  local m, e = MODES[i], mixReport.mode[i]
  if m == nil or m.ch == nil then return nil, nil end
  if e == nil or e.gated == 0 then return false, "no gate" end
  if not e.instant then return false, "slow/delay" end
  local want = (m.kind == "ramp") and MULTIPLEX.REPLACE or MULTIPLEX.ADD
  if e.mux ~= nil and e.mux ~= want then
    return false, (m.kind == "ramp") and "not REPL" or "not ADD"
  end
  -- The throttle gate must be its own switch (L1 = position 4 AND trigger),
  -- not the attitude trigger -- otherwise raising the trigger during a roll
  -- test would open the throttle channel. SR-14.
  if m.kind == "ramp" then
    for j = 1, exposedModes() do
      local o = mixReport.mode[j]
      if MODES[j].kind == "ladder" and o and o.switch and e.switch == o.switch then
        return false, "gate=attitude"
      end
    end
  end
  return true, nil
end

-- Throttle is blocked outright on a failed check; the attitude axes only warn.
-- Rationale: attitude fails safe unaided (GV 0 is inert on an ADD line), so a
-- false positive there would block useful work for no safety gain. Throttle
-- has no neutral value (R-02), so a bad gate there is the dangerous case.
local function modeBlocked(i)
  if MODES[i].kind ~= "ramp" then return false end
  local ok = mixVerdict(i)
  return ok == false
end

---------------------------------------------------------------------------
-- Sequence maths
---------------------------------------------------------------------------

local function amplitudeFor(n)                                  -- FR-22, FR-40
  return clamp(n * cfg.amplStepPct, 0, LIMIT.amplPct)
end

local function stepTicksFor(n)                                  -- FR-24a
  if cfg.cycles <= 1 then return cfg.stepTicks end
  local span = cfg.stepMinTicks - cfg.stepTicks
  local t    = cfg.stepTicks + span * (n - 1) / (cfg.cycles - 1)
  return clamp(math.floor(t + 0.5), LIMIT.stepMin, LIMIT.stepMax)   -- SR-05
end

local function phaseDuration(p, n)
  if p.dur == "gap" then return cfg.gapTicks end
  -- The negative half of the 1-2-1 runs for twice the step duration. Bounded
  -- by construction: stepTicksFor is already clamped, so this cannot exceed
  -- 2 x LIMIT.stepMax (SR-05).
  if p.dur == "step2" then return stepTicksFor(n) * 2 end
  return stepTicksFor(n)
end

local function phaseValue(p, n)
  if p.sign == 0 then return 0 end                              -- FR-09
  return p.sign * amplitudeFor(n)
end

local function rampThrottleAt(elapsed)                          -- FR-45
  local frac = clamp(elapsed / cfg.rampTicks, 0, 1)
  return cfg.rampFromPct + (cfg.rampToPct - cfg.rampFromPct) * frac
end

---------------------------------------------------------------------------
-- Input reading
---------------------------------------------------------------------------

local function readSelection()                                  -- FR-12, FR-13
  local n = cfg.selectorPositions
  local v = read(fields.selector)
  return clamp(math.floor((v + 1024) * n / 2048) + 1, 1, n)
end

local function triggerValue()
  return read(fields.trigger)
end

local function stickMoved(idx, reference)                       -- FR-46
  local id = fields.stick[idx]
  if id == nil then return false end
  return math.abs(read(id) - reference) > pctToCounts(cfg.abortPct)
end

---------------------------------------------------------------------------
-- State transitions
---------------------------------------------------------------------------

local function enterReady()
  state = STATE.READY
  neutralAll()
end

local function abortRun(reason)                                 -- SR-01, SR-02
  abortInfo = {
    cycle = cycle,
    phase = (MODES[runMode].kind == "ramp") and "RAMP"
            or (PHASES[phaseIdx] and PHASES[phaseIdx].name or "-"),
    why   = reason,
  }
  commandAttitude(0, 0)
  mirrorThrottle()
  setMarker(nil, nil)
  state = STATE.ABORTED
  beep(600, 400, -1)            -- falling sweep 600->200
end

local function completeRun()
  commandAttitude(0, 0)
  mirrorThrottle()              -- throttle cuts straight back to the pilot
  setMarker(nil, nil)
  state = STATE.COMPLETE
  beep(700, 300, 2)             -- rising sweep 700->1300
end

local function startRun()
  runMode     = modeIdx                                         -- latch FR-14
  cycle       = 1
  phaseIdx    = 1
  runStart    = getTime()
  phaseStart  = runStart
  abortInfo   = nil
  stickAtTrig = read(fields.stick[runMode])                     -- FR-46
  state       = STATE.RUNNING
  setMarker(runMode, 1)                                         -- FR-34
  if MODES[runMode].kind == "ramp" then
    setGv(MODES[runMode].gv, gvFromThrottle(cfg.rampFromPct))
    beep(300, 250, 3)
  else
    commandAttitude(phaseValue(PHASES[1], cycle), runMode)
    phaseCue(PHASES[1], cycle)
  end
end

local function advancePhase()
  local nextIdx = phaseIdx + 1
  if nextIdx == #PHASES and cycle >= cfg.cycles then return false end
  if nextIdx > #PHASES then
    if cycle >= cfg.cycles then return false end
    cycle   = cycle + 1
    nextIdx = 1
    setMarker(runMode, cycle)
  end
  phaseIdx   = nextIdx
  phaseStart = getTime()
  commandAttitude(phaseValue(PHASES[phaseIdx], cycle), runMode)  -- FR-32
  phaseCue(PHASES[phaseIdx], cycle)                              -- FR-37a
  return true
end

---------------------------------------------------------------------------
-- Per-cycle logic
---------------------------------------------------------------------------

local function serviceRunning(now)
  -- Abort conditions first, before any command is computed (FR-28).
  if triggerValue() < trigFire then abortRun("TRIGGER"); return end -- SR-01
  if stickMoved(runMode, stickAtTrig) then abortRun("STICK"); return end
  if modeIdx ~= runMode then abortRun("SELECTOR"); return end        -- FR-48
  if now - runStart > LIMIT.runTicks then abortRun("TIMEOUT"); return end

  local m = MODES[runMode]

  if m.kind == "ramp" then
    local elapsed = now - runStart
    if elapsed > cfg.rampTicks then
      completeRun()
    else
      setGv(m.gv, gvFromThrottle(rampThrottleAt(elapsed)))
    end
    return
  end

  local p = PHASES[phaseIdx]
  if now - phaseStart >= phaseDuration(p, cycle) then            -- FR-26
    if not advancePhase() then completeRun() end
  end
end

local function serviceIdleOrReady()
  local trig = triggerValue()
  mirrorThrottle()

  if state == STATE.IDLE or state == STATE.COMPLETE or state == STATE.ABORTED then
    if trig < trigRearm then enterReady() end                  -- SR-07, SR-12
    return
  end

  if trig >= trigFire and not trigWasHigh then                 -- rising edge
    local m = MODES[modeIdx]
    if m.kind == "none" then                                    -- FR-49
      state = STATE.IDLE
      beep(200, 500)
      return
    end
    if modeBlocked(modeIdx) then                                -- FR-53
      state = STATE.IDLE
      beep(200, 300); beep(200, 300)
      return
    end
    if m.centred and math.abs(read(fields.stick[modeIdx]))
                     > pctToCounts(CENTRE_TOL_PCT) then
      state = STATE.IDLE                                        -- SR-13
      beep(300, 400)
      return
    end
    startRun()
  end
end

---------------------------------------------------------------------------
-- Source selection (SETUP)
---------------------------------------------------------------------------

local function buildAvailable()
  available = {}
  for _, s in ipairs(SOURCES) do
    if resolve(s.name) then available[#available + 1] = s end
  end
end

-- Position-count hint for a source name, or nil if it is not one we know.
local function posHintFor(name)
  if type(name) ~= "string" then return nil end
  for _, s in ipairs(SOURCES) do
    if s.name == string.upper(name) then return s.pos end
  end
  return nil
end

-- Step through the resolved sources, skipping `other` so the trigger and the
-- selector can never be bound to the same control (FR-16). Returns an entry.
local function cycleSource(current, other, dir)
  if #available == 0 then return nil end
  local at = 1
  for i, s in ipairs(available) do if s.name == current then at = i end end
  for _ = 1, #available do
    at = at + dir
    if at < 1 then at = #available end
    if at > #available then at = 1 end
    if available[at].name ~= other then return available[at] end
  end
  return nil
end

-- Re-resolve after any source change, revalidate, and force the state machine
-- back to IDLE so a trigger that is already high cannot fire on the new
-- binding (SR-07, FR-54).
local function applySources()
  cfg.triggerPct = clamp(math.floor(cfg.triggerPct),
                         LIMIT.trigPctMin, LIMIT.trigPctMax)
  deriveThresholds()

  fields.selector = resolve(cfg.selectorSource)
  fields.trigger  = resolve(cfg.triggerSource)

  fault = nil
  if fields.selector == nil then
    fault = "'" .. tostring(cfg.selectorSource) .. "' not found - Multipos?"
  elseif fields.trigger == nil then
    fault = "trigger '" .. tostring(cfg.triggerSource) .. "' not found"
  else
    for i = 1, #MODES do
      if MODES[i].stick and fields.stick[i] == nil then
        fault = "stick '" .. MODES[i].stick .. "' not found"
        break
      end
    end
  end

  mixReport   = checkMixers()
  state       = STATE.IDLE
  trigWasHigh = true
  modeIdx     = (fault == nil) and readSelection() or 1
  neutralAll()
end

local SETUP_ROWS = {
  { label = "Select", kind = "source" },
  { label = "Pos",    kind = "int"    },
  { label = "Trig",   kind = "source" },
  { label = "Thresh", kind = "pct"    },
  { label = "Abort",  kind = "pct"    },
  { label = "Diagnostics", kind = "page" },
}

local function setupEvent(event)
  if event == EVT_EXIT then
    if editing then editing = false; return end
    if cfgDirty then saveConfig(); cfgDirty = false end
    page = PAGE.MAIN
    return
  end

  if event == EVT_ENTER then
    local row = SETUP_ROWS[cursor]
    if row.kind == "page" then page = PAGE.DIAG; return end
    editing = not editing
    return
  end

  local dir = 0
  if event == EVT_NEXT then dir = 1 elseif event == EVT_PREV then dir = -1 end
  if dir == 0 then return end

  if not editing then
    cursor = cursor + dir
    if cursor < 1 then cursor = #SETUP_ROWS end
    if cursor > #SETUP_ROWS then cursor = 1 end
    return
  end

  if cursor == 1 then
    local s = cycleSource(cfg.selectorSource, cfg.triggerSource, dir)
    if s then
      cfg.selectorSource = s.name
      -- Adopt the new control's position count, so the exposed tests follow
      -- the hardware instead of the count left over from the last source.
      cfg.selectorPositions = clamp(s.pos, LIMIT.posMin,
                                    math.min(LIMIT.posMax, #MODES))
    end
  elseif cursor == 2 then
    cfg.selectorPositions = clamp(cfg.selectorPositions + dir, LIMIT.posMin,
                                  math.min(LIMIT.posMax, #MODES))
  elseif cursor == 3 then
    local s = cycleSource(cfg.triggerSource, cfg.selectorSource, dir)
    if s then cfg.triggerSource = s.name end
  elseif cursor == 4 then
    cfg.triggerPct = clamp(cfg.triggerPct + dir * 5,
                           LIMIT.trigPctMin, LIMIT.trigPctMax)
  elseif cursor == 5 then
    cfg.abortPct = clamp(cfg.abortPct + dir * 5,
                         LIMIT.abortPctMin, LIMIT.abortPctMax)
  else
    return
  end
  cfgDirty = true
  applySources()
end

---------------------------------------------------------------------------
-- Display -- 128 x 64 mono, one screen per page, no scrolling
---------------------------------------------------------------------------

-- Every page starts here, and this is the ONLY place the screen is cleared.
-- Without the clear each frame draws over the last and the display smears into
-- an unreadable mess within a second, while the control logic carries on
-- working normally -- so it looks like a display fault, not a code fault.
local function header(title)
  lcd.clear()
  lcd.drawFilledRectangle(0, 0, SCR_W, 9)
  lcd.drawText(2, 1, "STEPS", INVERS)
  lcd.drawText(SCR_W - 2 - (#title * 5), 1, title, INVERS + SMLSIZE)
end

local function drawBar(x, y, w, h, frac)
  lcd.drawRectangle(x, y, w, h)
  local fill = math.floor((w - 2) * clamp(frac, 0, 1))
  if fill > 0 then lcd.drawFilledRectangle(x + 1, y + 1, fill, h - 2) end
end

local function drawMain()
  header(state)

  if fault then
    lcd.drawText(2, 16, "CONFIG FAULT", MIDSIZE)
    lcd.drawText(2, 34, fault, SMLSIZE)
    lcd.drawText(2, 54, "ENT setup  RTN exit", SMLSIZE)
    return
  end

  local shown = (state == STATE.RUNNING) and runMode or modeIdx
  local m     = MODES[shown]

  lcd.drawText(2, 11, string.format("%d  %s", shown, m.name))

  -- Mixer warning flag: the attitude axes only warn, throttle is blocked.
  local mv = mixVerdict(shown)
  if mv == false then
    lcd.drawText(SCR_W - 26, 11, modeBlocked(shown) and "BLOCK" or "MIX?", SMLSIZE)
  end

  if state == STATE.RUNNING and m.kind == "ramp" then
    local elapsed = getTime() - runStart
    lcd.drawText(2, 21, string.format("Thr %d%%",
      math.floor(rampThrottleAt(elapsed) + 0.5)))
    lcd.drawText(2, 31, string.format("RAMP %.1f/%.1fs",
      elapsed / 100, cfg.rampTicks / 100))
    drawBar(2, 42, SCR_W - 4, 8, elapsed / cfg.rampTicks)

  elseif state == STATE.RUNNING then
    local sign = PHASES[phaseIdx].sign
    lcd.drawText(2, 21, string.format("Cyc %d/%d", cycle, cfg.cycles))
    lcd.drawText(66, 21, string.format("Amp %d%%", sign * amplitudeFor(cycle)))
    lcd.drawText(2, 31, string.format("%s T%.2f %.1fs", PHASES[phaseIdx].name,
      stepTicksFor(cycle) / 100, (getTime() - runStart) / 100))
    drawBar(2, 42, SCR_W - 4, 8, cycle / cfg.cycles)

  elseif state == STATE.ABORTED and abortInfo then
    lcd.drawText(2, 21, "ABORT: " .. abortInfo.why)
    lcd.drawText(2, 31, string.format("at %d %s", abortInfo.cycle, abortInfo.phase))
    lcd.drawText(2, 42, "lower trigger to re-arm", SMLSIZE)

  elseif state == STATE.COMPLETE then
    lcd.drawText(2, 21, "done")
    lcd.drawText(2, 42, "lower trigger to re-arm", SMLSIZE)

  elseif state == STATE.IDLE then
    lcd.drawText(2, 21, "lower trigger", SMLSIZE)

  elseif m.kind == "none" then
    lcd.drawText(2, 21, "no test on this pos", SMLSIZE)

  elseif m.kind == "ramp" then
    lcd.drawText(2, 21, "ready -- raise trigger", SMLSIZE)
    lcd.drawText(2, 31, string.format("ramp %d-%d%% in %.1fs",
      cfg.rampFromPct, cfg.rampToPct, cfg.rampTicks / 100), SMLSIZE)
  else
    lcd.drawText(2, 21, "ready -- raise trigger", SMLSIZE)
    lcd.drawText(2, 31, string.format("T%.1f-%.1f G%.1f x%d",
      cfg.stepTicks / 100, cfg.stepMinTicks / 100,
      cfg.gapTicks / 100, cfg.cycles), SMLSIZE)
  end

  lcd.drawText(2, 54, "ENT setup  RTN exit", SMLSIZE)
end

local function drawSetup()
  header("SETUP")

  -- The Pos row shows the live decoded position beside the count, so the
  -- pilot can flick the control through its detents and see directly whether
  -- the count matches the hardware (FR-50).
  local live = (fault == nil) and readSelection() or 0
  local values = {
    srcLabel(cfg.selectorSource),
    string.format("%d  now:%d", cfg.selectorPositions, live),
    srcLabel(cfg.triggerSource),
    string.format("%d%%", cfg.triggerPct),
    string.format("%d%%", cfg.abortPct),
    "",
  }

  -- 7 px spacing: six rows plus the help line have to fit 64 px, so both the
  -- label and the value must be SMLSIZE. drawText takes only FOUR arguments --
  -- passing SMLSIZE as a fifth is silently ignored and leaves the default
  -- ~8 px font, which overlaps at this pitch. Fold it into the flags.
  for i = 1, #SETUP_ROWS do
    local y    = 4 + i * 7
    local attr = SMLSIZE
    if i == cursor then
      attr = SMLSIZE + (editing and (INVERS + BLINK) or INVERS)
    end
    lcd.drawText(2, y, SETUP_ROWS[i].label, attr)
    if values[i] ~= "" then lcd.drawText(62, y, values[i], attr) end
  end

  -- The trigger source and its threshold are also baked into the mixer gates,
  -- so warn where it matters rather than burning a line on every page.
  local help
  if editing then
    help = "ENT set  RTN cancel"
  elseif cursor == 3 or cursor == 4 then
    help = "gates must match!"
  else
    help = "ENT edit  RTN back"
  end
  lcd.drawText(2, 54, help, SMLSIZE)
end

local function drawDiag()
  header("DIAG")

  local sel = fields.selector and read(fields.selector) or 0
  lcd.drawText(2, 11, string.format("%s %5d p%d",
    srcLabel(cfg.selectorSource), sel,
    (fault == nil) and readSelection() or 0), SMLSIZE)
  lcd.drawText(2, 19, string.format("%s %5d  fire%d", srcLabel(cfg.triggerSource),
    fields.trigger and read(fields.trigger) or 0, trigFire), SMLSIZE)

  if mixReport and mixReport.available then
    local y = 28
    for i = 1, exposedModes() do
      if MODES[i].ch ~= nil and y <= 44 then
        local ok, why = mixVerdict(i)
        local e = mixReport.mode[i]
        lcd.drawText(2, y, string.format("CH%d %s sw%s %s",
          MODES[i].ch + 1, MODES[i].name,
          e and e.switch and tostring(e.switch) or "-",
          ok and "ok" or (why or "?")), SMLSIZE)
        y = y + 8
      end
    end
  else
    lcd.drawText(2, 28, "mixers: " ..
      ((mixReport and mixReport.note) or "unchecked"), SMLSIZE)
  end

  -- %.0f, not %d: collectgarbage returns a float and Lua 5.3 rejects a float
  -- with no integer representation in %d (NR-10).
  lcd.drawText(2, 54, string.format("%.0f/%.0fk aud:%s %s", memNow, memPeak,
    AUDIO_MODE, (cfgSaved == false) and "SAVE!" or ""), SMLSIZE)
end

---------------------------------------------------------------------------
-- Entry points
---------------------------------------------------------------------------

local function init()
  loadConfig()
  sanitiseConfig()
  buildAvailable()

  fields.stick = {}
  for i = 1, #MODES do
    if MODES[i].stick then fields.stick[i] = resolve(MODES[i].stick) end
    if MODES[i].kind == "ramp" then THR_MODE = i end
  end

  applySources()    -- resolves selector/trigger, validates, runs the mix check

  page    = PAGE.MAIN
  cursor  = 1
  editing = false
  state   = STATE.IDLE
  trigWasHigh = true
end

local function run(event)
  sampleMemory()

  -- Configuration pages never command anything. Entering one while a run is
  -- in progress aborts it first (FR-54).
  if page ~= PAGE.MAIN then
    if state == STATE.RUNNING then abortRun("SETUP") end
    state = STATE.IDLE
    neutralAll()
    if page == PAGE.SETUP then
      setupEvent(event)
    elseif event == EVT_EXIT then
      page = PAGE.SETUP
    end
    if page == PAGE.SETUP then drawSetup() else drawDiag() end
    return 0
  end

  if fault then
    if event == EVT_ENTER then page = PAGE.SETUP; return 0 end
    if event == EVT_EXIT then return 1 end
    drawMain()
    return 0
  end

  local now = getTime()

  -- Read the selector every cycle, not only when idle: serviceRunning()
  -- compares it against the latched runMode to detect the pilot moving it
  -- mid-run (FR-48), which cannot work off a stale value.
  modeIdx = readSelection()

  if state == STATE.RUNNING then
    serviceRunning(now)
  else
    serviceIdleOrReady()
  end

  trigWasHigh = triggerValue() >= trigFire

  -- SETUP is unreachable mid-run: the run must be stopped deliberately first.
  if event == EVT_ENTER and state ~= STATE.RUNNING then
    page   = PAGE.SETUP
    cursor = 1
    return 0
  end

  -- Explicit EXIT (FR-03). Neutralise before terminating (FR-04). A force-
  -- close skips this, which is why the mixer gates -- not this line -- are the
  -- actual failsafe (SR-03, FR-05, R-02).
  if event == EVT_EXIT then
    if state == STATE.RUNNING then abortRun("EXIT") end
    commandAttitude(0, 0)
    setMarker(nil, nil)
    return 1
  end

  drawMain()
  return 0
end

return { init = init, run = run }
