-- ============================================================
-- Random Destination
-- Rolls a random final boss each run (5 candidates), plus an
-- independent 50% Delirium roll. Display only; results saved.
-- R restart / new save -> reroll. Continue -> keep result.
--
-- CRASH NOTE (learned the hard way, do not undo):
--   Loading a nonexistent .anm2/.fnt resource does NOT raise a catchable
--   Lua error -- the engine segfaults and writes a minidump with no log
--   entry, and pcall() does NOT save you. Font:Load() is the exception: it
--   is safe to probe via IsLoaded(), which is why font paths are probed
--   while sprite paths are only ever the ones known to exist.
-- ============================================================

local mod = RegisterMod("RandomDestination", 1)

-- ==================== Config ====================
local CONFIG = {
	MainSpinMs    = 2500, -- main reel spin duration (ms)
	MainPauseMs   = 900,  -- main result hold duration
	DeliSpinMs    = 1500, -- delirium reel spin duration
	DeliPauseMs   = 700,  -- delirium result hold duration
	ReelSpacing   = 118,  -- spacing between reel icons (px)
	CenterScale   = 1.6,  -- center icon scale
	SideScale     = 0.9,  -- side icon scale
	FallbackCharW = 6.0,  -- approx char width at scale 1 (English fallback only)
}

-- ==================== Trigger key ====================
-- Deliberately NOT Keyboard.KEY_SPACE: in Isaac SPACE is the default
-- "use active item" key. Triggering the roll on it would fire (and waste) the
-- character's starting active item -- Isaac's D6, Magdalene's Yum Heart,
-- Apollyon's Void, Bethany's Lemegeton... -- and restoring the charge
-- afterwards would NOT undo the effect, which breaks the display-only rule.
-- Change ROLL_KEY to any key you prefer; ROLL_KEY_LABEL is what the prompt shows.
local ROLL_KEY = (Keyboard ~= nil and Keyboard.KEY_ENTER) or 13
local ROLL_KEY_LABEL = { cn = "Enter / 手柄 A", en = "ENTER / PAD A" }

-- Gamepad support: the pad's A button is ACTION_MENUCONFIRM ("Enter on
-- keyboard; A on Controller"). Polling the action (not a raw button id) also
-- respects the player's own remap. See padActions() below for the details.
-- Reason this exists: pad players had to reach for the keyboard to press
-- ENTER, and ENTER is the P2-join key -- so confirming the roll accidentally
-- started co-op. With this they never touch the keyboard at all.
--
-- IMPORTANT: query ONLY the player's own pad slot (EntityPlayer.ControllerIndex,
-- 0 = keyboard player, 1+ = a real pad -- same trick EID uses). Never scan
-- slots 0..3: empty controller slots return garbage "true" from
-- IsActionPressed/Triggered, which made the pending screen auto-roll the
-- instant a run started and the final screen dismiss itself right away.
local function padControllerIdx()
	local p = (Isaac ~= nil and Isaac.GetPlayer ~= nil) and Isaac.GetPlayer(0) or nil
	if p == nil or p.ControllerIndex == nil then return -1 end
	return p.ControllerIndex
end

-- Pad A = ACTION_MENUCONFIRM (docs: "Enter on keyboard; A on Controller").
-- The four ACTION_SHOOT* entries are kept as a fallback for older builds.
--
-- CRITICAL: there is no ButtonAction.ACTION_SHOOT in Repentance+ -- reading it
-- yields nil, and passing that nil into Input.IsActionTriggered throws inside
-- EID's input hook (EID replaces Input.IsActionTriggered; its wrapper type
-- checks arg #1). The throw aborts the whole PostRender callback chain, so our
-- own render callback dies before it ever draws -> the UI simply never appears.
-- Keyboard players never reached that call (their controller index is 0), and
-- pausing skips the poll entirely, which is exactly why the UI was only
-- visible while paused / using a card / in the console / between rooms.
-- Rule: never hand a nil action id to an Input.* function.
local PAD_ACTIONS = nil
local function padActions()
	if PAD_ACTIONS ~= nil then return PAD_ACTIONS end
	PAD_ACTIONS = {}
	if ButtonAction ~= nil then
		local names = {
			"ACTION_MENUCONFIRM", -- A on controller, Enter on keyboard
			"ACTION_SHOOTLEFT", "ACTION_SHOOTRIGHT",
			"ACTION_SHOOTUP", "ACTION_SHOOTDOWN",
		}
		for _, n in ipairs(names) do
			local v = ButtonAction[n]
			if type(v) == "number" then PAD_ACTIONS[#PAD_ACTIONS + 1] = v end
		end
	end
	return PAD_ACTIONS
end

-- Edge only (pressed this frame), never "held": analog triggers report a
-- permanent held state, which would either jam the pending screen or arm it
-- once and then auto-roll + dismiss the result instantly.
-- pcall: mods like EID replace Input.IsActionTriggered; if their wrapper throws
-- we must NOT let it kill our render callback -- swallow and carry on.
--
-- 2026-12-06 FIX (J514 regression, verified with a ViGEm virtual pad):
--   The old code trusted EntityPlayer.ControllerIndex as the pad slot and
--   required c > 0. Since the 2026-11-19 J514 build, the keyboard player
--   reports -2 (0xFFFFFFFE) and a gamepad is NOT reflected there even while
--   connected; OS-level XInput shows the pad delivering input (slot 1), but
--   every Input.IsActionPressed/Triggered query on slots {-2,0..3} returned
--   false -- which is exactly the workshop reports "pad A does nothing".
--   Fix: do not trust the player index at all. Scan the player's own index
--   PLUS the legacy pad range 0..3 and implement our own rising-edge detector
--   (false -> true transition on IsActionPressed). Rising edges are immune to
--   the empty-slot garbage-true problem: garbage is constant true and never
--   transitions, so it can neither auto-roll the pending screen nor jam it.
--   (The old "never scan slots" rule applied to held-state polling only.)
-- Edge state lives in its own table declared BEFORE use (the UI table is
-- declared much further down; referencing it here would read a *global* UI).
local padEdgePrev = {}
local function padTapped()
	if Input == nil or Input.IsActionPressed == nil then return false end
	local own = padControllerIdx()
	local prev = padEdgePrev
	local tapped = false
	local seen = {}
	local slots = { own, 0, 1, 2, 3 }
	for _, s in ipairs(slots) do
		if type(s) == "number" and s ~= -1 then
			for _, a in ipairs(padActions()) do
				local key = tostring(s) .. ":" .. tostring(a)
				seen[key] = true
				local ok, res = pcall(Input.IsActionPressed, a, s)
				local cur = (ok and res == true) or false
				if prev[key] == false and cur then
					tapped = true
				end
				prev[key] = cur
			end
		end
	end
	for k in pairs(prev) do
		if not seen[k] then prev[k] = nil end
	end
	padEdgePrev = prev
	return tapped
end

-- Boss icons: gfx/bosses/bosses.anm2 (6 frames, 64x64, centre pivot) + a dark
-- overlay behind the UI. Flip to false to fall back to the text-only layout.
local USE_SPRITES = true

-- ==================== Font ====================
-- CJK bitmap font (BMFont v3, 19437 glyphs, 10px advance per CJK char).
-- Candidates are probed in order; the first that loads wins. Order matters:
--   1-2. filesystem paths relative to the game root -- the ONLY form proven
--        to load this font. Font:Load resolves plain "font/..." paths against
--        the game's PACKED resources, not the mod resource mount, so our own
--        font is unreachable that way (verified: "font/eid_cn_default.fnt"
--        fails while "font/upheavalextended.fnt", a packed game font, loads).
--   3-4. mount-style paths, kept as a hail-mary for environments where the
--        resource mount does cover fonts.
-- The game's own Chinese fonts (upheavalextended etc.) are deliberately NOT
-- candidates: their glyph metrics are much larger than this font's and they
-- lack some glyphs we use (e.g. the fullwidth "?"), which wrecks the layout.
-- Worst case we fall back to the built-in English font, which is safe.
-- NOTE: Steam Workshop renames the mod folder to "<name>_<workshopid>" for
-- subscribers, breaking candidates 1-2 there. After the first upload, add the
-- renamed path here as an extra candidate and push an update.
local FONT_CANDIDATES = {
	-- Local / unpacked copy: matches the <directory> in metadata.xml.
	"mods/randomdestination/resources/font/eid_cn_default.fnt",
	-- Workshop installs. Steam copies the item into
	-- mods/<directory>_<workshopid> AND keeps the master copy under
	-- steamapps/workshop/content/<appid>/<id>; both are probed because the
	-- relative path to the latter only works when game and workshop share a
	-- Steam library.
	"mods/randomdestination_3821352494/resources/font/eid_cn_default.fnt",
	"../../workshop/content/250900/3821352494/resources/font/eid_cn_default.fnt",
	"../mods/randomdestination/resources/font/eid_cn_default.fnt",
	"font/eid_cn_default.fnt",
	"resources/font/eid_cn_default.fnt",
	-- Last resort: the game's own Chinese fonts. Safe now that drawCentered()
	-- normalises glyph size (see DESIGN_UNIT), so they render at the same
	-- visual size as the bundled font instead of overflowing the layout.
	"font/upheavalextended.fnt",
	"font/teammeatfontextended10.fnt",
}

-- ==================== Boss pool ====================
-- Frame numbers must match bosses.png / bosses.anm2.
local FRAMES = {
	MegaSatan = 0,
	Mother    = 1,
	Beast     = 2,
	Lamb      = 3,
	BlueBaby  = 4,
	Delirium  = 5,
}

-- Bilingual labels: cn is used when the CJK font loads, en otherwise.
local MAIN_POOL = {
	{ frame = FRAMES.MegaSatan, cn = "超级撒旦", en = "Mega Satan" },
	{ frame = FRAMES.Mother,    cn = "见证者",   en = "Mother"    },
	{ frame = FRAMES.Beast,     cn = "祸兽",     en = "The Beast" },
	{ frame = FRAMES.Lamb,      cn = "羔羊",     en = "The Lamb"  },
	{ frame = FRAMES.BlueBaby,  cn = "小蓝人",   en = "???"       },
}

local DELI_POOL = {
	{ frame = FRAMES.Delirium, cn = "百变怪", en = "Delirium"    },
	{ cross = true,            cn = "无",     en = "No Delirium" },
}

-- UI strings
local TXT = {
	RollDone    = { cn = "抽 取 完 成",        en = "R O L L   D O N E"      },
	DestTitle   = { cn = "最终目标",           en = "Destination"            },
	DestRolling = { cn = "最终目标 抽取中...", en = "Destination  Rolling..." },
	DeliTitle   = { cn = "百变怪判定",         en = "Delirium Check"         },
	DeliRolling = { cn = "百变怪 判定中...",   en = "Delirium  Rolling..."   },
	TargetLabel = { cn = "本次目标",           en = "Destination"            },
	DeliYes     = { cn = "百变怪：加入",       en = "Delirium: YES"          },
	DeliNo      = { cn = "无百变怪",           en = "No Delirium"            },
	DeliNA      = { cn = "百变怪：不可挑战",   en = "Delirium: N/A"          },
	PressKey    = { cn = "按 %s 开始",         en = "Press %s to begin"      },
	DeliTabYes  = { cn = "百变怪：打",         en = "Delirium: YES"          },
	DeliTabNo   = { cn = "百变怪：不打",       en = "Delirium: NO"           },
	WaitTitle   = { cn = "随 机 目 标",        en = "R A N D O M   D E S T"  },
	WaitHint    = { cn = "按 %s 开始抽取",     en = "Press %s to roll"       },
	-- ASCII "?" on purpose: the fullwidth "？" is missing from some fonts
	-- (e.g. the game's own Chinese font), where it renders as nothing at all.
	WaitQ       = { cn = "?",                  en = "?"                      },
}

-- ==================== Sound ====================
-- Reel tick: the whoosh the character-select screen plays when the cursor
-- moves. Referenced by enum name only; if a build lacks it, ticks are skipped
-- (logged once) instead of crashing.
local TICK_SOUND = nil
if SoundEffect ~= nil then
	TICK_SOUND = SoundEffect.SOUND_CHARACTER_SELECT_RIGHT
		or SoundEffect.SOUND_CHARACTER_SELECT_LEFT
end

local tickSoundWarned = false
local function playTick()
	if TICK_SOUND == nil or SFXManager == nil then
		if not tickSoundWarned then
			tickSoundWarned = true
			Isaac.DebugString("[RandomDest] tick sound unavailable in this build")
		end
		return
	end
	pcall(function()
		SFXManager():Play(TICK_SOUND, 0.65, 0, false, 1)
	end)
end

-- ==================== Resources (lazy) ====================
local res = { loaded = false, font = nil, fontScale = 1.0, dest = nil, overlay = nil }
local lastDestFrame = -1

-- Picks cn when the CJK font is live, en when we fell back to the built-in font.
local function tr(t)
	if res.font ~= nil and t.cn ~= nil then return t.cn end
	return t.en
end

-- Formats a string that embeds the trigger key name ("按 Enter 开始抽取").
local function trk(t)
	local label = res.font ~= nil and ROLL_KEY_LABEL.cn or ROLL_KEY_LABEL.en
	return string.format(tr(t), label)
end

local function itemName(item)
	if res.font ~= nil and item.cn ~= nil then return item.cn end
	return item.en
end

-- CJK glyphs are ~square, so normalising by the font's per-glyph advance keeps
-- any font at the same visual size. Without this, a font whose glyphs are wider
-- than DESIGN_UNIT (e.g. the game's own Chinese font) overflows the fixed row
-- spacing and the lines collide. All layout constants assume DESIGN_UNIT.
local DESIGN_UNIT = 10.0

-- Multiplier that maps a loaded font onto DESIGN_UNIT (1.0 on failure).
local function measureFontScale(f)
	local ok, w = pcall(function() return f:GetStringWidthUTF8("中") end)
	if not ok or type(w) ~= "number" or w <= 0 then return 1.0 end
	local s = DESIGN_UNIT / w
	if s < 0.25 then return 0.25 end
	if s > 4.0 then return 4.0 end
	return s
end

local function loadFont()
	for _, p in ipairs(FONT_CANDIDATES) do
		local f = nil
		pcall(function()
			local t = Font()
			t:Load(p, "") -- second arg is required (empty string)
			t:SetMissingCharacter(2)
			if t:IsLoaded() then f = t end
		end)
		if f ~= nil then
			res.font = f
			res.fontScale = measureFontScale(f)
			Isaac.DebugString(string.format(
				"[RandomDest] CJK font OK: %s (scale=%.2f)", p, res.fontScale))
			return
		end
		Isaac.DebugString("[RandomDest] font probe failed: " .. p)
	end
	Isaac.DebugString("[RandomDest] no CJK font, falling back to built-in English font")
end

local function loadResources()
	if res.loaded then return end
	res.loaded = true
	loadFont()
	if not USE_SPRITES then return end
	local ok, err = pcall(function()
		res.dest = Sprite()
		res.dest:Load("gfx/bosses/bosses.anm2", true)
		res.dest:Play("Destination", true)
		res.overlay = Sprite()
		res.overlay:Load("gfx/randomdest_overlay.anm2", true)
		res.overlay:Play("Idle", true)
	end)
	if not ok then
		Isaac.DebugString("[RandomDest] sprite load failed: " .. tostring(err))
		res.dest = nil
		res.overlay = nil
	end
end

-- ==================== Runtime state ====================
local UI = {
	active = false,  -- lottery UI is on screen
	pending = false, -- pre-roll screen: waiting for the trigger key
	armed = false,   -- trigger key has been seen released at least once this run
	armedLogged = false,
	state = "idle", -- main_spin / main_pause / deli_spin / deli_pause / final
	elapsed = 0,
	lastNow = 0,
	mainStart = 1, mainTarget = 1, mainSteps = 16,
	deliStart = 1, deliTarget = 1, deliSteps = 8,
	lastReelStep = 0, -- last reel index that already played its tick sound
}

local runInfo = { known = false, mainIdx = 1, delirium = false }

-- Plays the tick once per reel index advance. UI.lastReelStep is reset to 0
-- whenever a spin starts, so the first real movement is what makes noise.
local function tickReel(steps)
	if steps ~= UI.lastReelStep then
		UI.lastReelStep = steps
		playTick()
	end
end

-- ==================== Text drawing ====================
-- NOTE: glyph sizes are normalised onto DESIGN_UNIT by measureFontScale()
-- (defined above, next to loadFont) so any font renders at the same visual size.
local function textW(text, scale)
	if res.font ~= nil then
		return res.font:GetStringWidthUTF8(text) * scale * res.fontScale
	end
	return #text * CONFIG.FallbackCharW * scale
end

local function drawCentered(text, cx, y, scale, k)
	if res.font ~= nil then
		local s = scale * res.fontScale
		res.font:DrawStringScaledUTF8(text, cx - textW(text, scale) / 2, y,
			s, s, k, 0, false)
	else
		Isaac.RenderScaledText(text, cx - textW(text, scale) / 2, y,
			scale, scale, k.Red, k.Green, k.Blue, k.Alpha)
	end
end

-- ==================== Visual units ====================
-- Draws the boss icon; returns false when there is no icon (text-only build,
-- or the "no delirium" slot), so callers can fall back to the name.
local function drawIcon(item, x, y, scale, alpha)
	if res.dest == nil or item.frame == nil then return false end
	res.dest.Scale = Vector(scale, scale)
	res.dest.Color = Color(1, 1, 1, alpha)
	if lastDestFrame ~= item.frame then
		res.dest:SetFrame("Destination", item.frame)
		lastDestFrame = item.frame
	end
	res.dest:Render(Vector(x, y))
	return true
end

local function drawName(item, x, y, scale, alpha)
	local k = item.cross and KColor(0.55, 0.55, 0.55, alpha) or KColor(1, 1, 1, alpha)
	drawCentered(itemName(item), x, y, scale, k)
end

-- Reel slot: icon with its name underneath (text-only fallback: name only).
local function drawReelItem(item, x, y, scale, alpha)
	if drawIcon(item, x, y, scale, alpha) then
		-- pivot is centred, so the icon bottom sits at y + 32*scale
		drawCentered(itemName(item), x, y + 32 * scale + 4, 0.8 * scale,
			KColor(1, 1, 1, alpha))
		return
	end
	drawName(item, x, y, scale, alpha)
end

local function drawReel(pool, startIdx, p)
	local cx = Isaac.GetScreenWidth() / 2
	local cy = Isaac.GetScreenHeight() * 0.5
	local steps = math.floor(p)
	local frac = p - steps
	local len = #pool
	for k = -3, 3 do
		local off = k - frac
		local d = math.abs(off)
		if d < 2.6 then
			local idx = ((startIdx - 1 + steps + k) % len) + 1
			local t = math.min(d / 1.6, 1)
			local scale = CONFIG.CenterScale + (CONFIG.SideScale - CONFIG.CenterScale) * t
			local alpha = 1 - 0.75 * t
			drawReelItem(pool[idx], cx + off * CONFIG.ReelSpacing, cy, scale, alpha)
		end
	end
end

local function drawOverlay()
	if res.overlay == nil then return end
	res.overlay.Scale = Vector(Isaac.GetScreenWidth() / 16, Isaac.GetScreenHeight() / 16)
	res.overlay.Color = Color(1, 1, 1, 0.82)
	res.overlay:Render(Vector(0, 0))
end

-- Spin/pause screen: title on top, then icon + name (or a single large name
-- when the icon build is unavailable).
local function drawResultScreen(title, item)
	local w = Isaac.GetScreenWidth()
	local h = Isaac.GetScreenHeight()
	drawCentered(tr(title), w / 2, h * 0.16, 1.8, KColor(1, 1, 1, 1))
	if drawIcon(item, w / 2, h * 0.42, 1.6, 1) then
		drawCentered(itemName(item), w / 2, h * 0.64, 2.0, KColor(1, 0.85, 0.4, 1))
	else
		drawCentered(itemName(item), w / 2, h * 0.46, 2.4, KColor(1, 0.85, 0.4, 1))
	end
end

-- Delirium line shared by the final screen and the TAB panel: "不可挑战"
-- when the destination is The Beast (the run ends there), else the 50/50 roll.
local function deliLine()
	if MAIN_POOL[runInfo.mainIdx].frame == FRAMES.Beast then
		return tr(TXT.DeliNA)
	end
	if res.font ~= nil then
		return runInfo.delirium and tr(TXT.DeliTabYes) or tr(TXT.DeliTabNo)
	end
	return runInfo.delirium and tr(TXT.DeliYes) or tr(TXT.DeliNo)
end

local function drawFinal()
	local w = Isaac.GetScreenWidth()
	local h = Isaac.GetScreenHeight()
	local cx = w / 2
	local main = MAIN_POOL[runInfo.mainIdx]
	-- the icon build needs more vertical room, so it uses its own layout
	local hasIcon = (res.dest ~= nil and main.frame ~= nil)
	local yDone  = hasIcon and 0.10 or 0.14
	local yLabel = hasIcon and 0.22 or 0.30
	local yDeli  = hasIcon and 0.80 or 0.66
	local yPress = hasIcon and 0.90 or 0.78
	drawCentered(tr(TXT.RollDone), cx, h * yDone, 1.6, KColor(1, 1, 1, 1))
	drawCentered(tr(TXT.TargetLabel), cx, h * yLabel, 1.2, KColor(0.85, 0.85, 0.85, 1))
	if hasIcon then
		drawIcon(main, cx, h * 0.45, 1.5, 1)
		drawCentered(itemName(main), cx, h * 0.67, 2.0, KColor(1, 0.85, 0.4, 1))
	else
		drawCentered(itemName(main), cx, h * 0.44, 2.4, KColor(1, 0.85, 0.4, 1))
	end
	drawCentered(deliLine(), cx, h * yDeli, 1.4, KColor(1, 1, 1, 0.9))
	local blink = 0.55 + 0.45 * math.sin(UI.elapsed / 220)
	drawCentered(trk(TXT.PressKey), cx, h * yPress, 1.4, KColor(1, 1, 1, blink))
end

-- Map key held? Hardened after the 2026-11-19 Repentance+ update, when the
-- TAB goal panel stopped showing for many subscribers.
--
-- EID (and the game's own built-in Item Descriptions) REPLACE these Input.*
-- functions with wrappers. Three independent failure modes are covered:
--   1. pcall EVERY call. A wrapper that throws on an unexpected arg aborts the
--      whole MC_POST_RENDER chain -- exactly what killed our UI in the
--      2026-10-22 pad incident -- so a broken hook must never reach our draw.
--   2. Pass force=true (3rd arg). EID's wrapper swallows controller-0 input
--      while its crafting search box is open; force forwards straight to the
--      native call. EID itself relies on this in eid_bagofcrafting.lua:875.
--   3. Probe the player's own controller slot as well as 0. The update changed
--      what ControllerIndex reports (keyboard players can now see a sentinel
--      such as -2 / 0xFFFFFFFE), so slot 0 alone is no longer reliable.
-- Also: never hand nil to Input.*, only accept numeric action / key ids.
local function safePressed(fn, id, slot)
	if fn == nil or type(id) ~= "number" then return false end
	-- force is the standard 3rd argument of Input.IsActionPressed /
	-- IsButtonPressed (EID itself passes it). It bypasses input hooks that
	-- would otherwise swallow the query. Native bindings ignore the extra
	-- argument, so this stays equivalent to the 2-arg form without EID.
	-- pcall keeps a broken hook from aborting the whole MC_POST_RENDER chain.
	local ok, res = pcall(fn, id, slot, true)
	return ok and res == true
end

-- GetActionValue is a lower-level read (0 or 1 on a keyboard). Some builds
-- still report the map key here even when IsActionPressed is intercepted.
local function safeValue(fn, id, slot)
	if fn == nil or type(id) ~= "number" then return false end
	local ok, res = pcall(fn, id, slot)
	return ok and type(res) == "number" and res > 0.5
end

local function mapSlots()
	local seen, slots = {}, {}
	local function add(s)
		if type(s) == "number" and not seen[s] then
			seen[s] = true
			slots[#slots + 1] = s
		end
	end
	-- 2026-11-19 REP+ update: ControllerIndex is no longer 0 for keyboard
	-- players. log.txt showed 4294967294 (= -2 as unsigned) and ALL input was
	-- reported on that index (pad-A roll and the dismiss both read held=true
	-- there), while slot 0 returned nothing. The previous "c < 16" filter
	-- silently dropped the ONLY valid slot, which is why TAB looked dead.
	-- Probe the player's real index FIRST, then 0 as a legacy fallback.
	-- We never scan arbitrary slots: the 2026-10-20 bug came from querying
	-- empty slots, which report garbage "true".
	local c = padControllerIdx()
	if c ~= nil and c ~= -1 then add(c) end
	add(0)
	return slots
end

local tabLastHeld = false
local tabLogFrames = 0

-- Dump every (action/key x slot x method) result once in a while. If the panel
-- ever stops showing again, one line of log.txt shows exactly which
-- combination the engine reports -- no more guessing about input plumbing.
local function tabProbeLine(slots)
	local parts = {}
	local function p(label, ok, hit)
		parts[#parts + 1] = label .. (not ok and "=E" or (hit and "=1" or "=0"))
	end
	if ButtonAction ~= nil then
		local actions = { ButtonAction.ACTION_MAP, ButtonAction.ACTION_MENUTAB }
		for _, a in ipairs(actions) do
			if type(a) == "number" then
				for _, s in ipairs(slots) do
					local o1, r1 = pcall(Input.IsActionPressed, a, s, true)
					p("a" .. a .. "@" .. s, o1, r1 == true)
					local o2, r2 = pcall(Input.GetActionValue, a, s)
					p("v" .. a .. "@" .. s, o2, type(r2) == "number" and r2 > 0.5)
				end
			end
		end
	end
	if Keyboard ~= nil then
		for _, s in ipairs(slots) do
			local o3, r3 = pcall(Input.IsButtonPressed, Keyboard.KEY_TAB, s, true)
			p("k@" .. s, o3, r3 == true)
			local o4, r4 = pcall(Input.IsButtonPressed, Keyboard.KEY_TAB, s)
			p("p@" .. s, o4, r4 == true)
		end
	end
	return table.concat(parts, " ")
end

local function isMapHeld()
	if Input == nil then return false end
	local slots = mapSlots()
	local held, via = false, "none"

	-- Channel 1: action ids (respects rebinding). ACTION_MENUTAB was probed
	-- here too, but the J835 build reports it as constantly held on pad
	-- slots (verified by a player log: "tab held=true via=action26@1" for
	-- minutes with no input), which pins the goal panel open permanently.
	-- Real TAB presses are covered by ACTION_MAP (player log: a13@1=1 on a
	-- real press) and by the raw-key channels below, so probing MENUTAB as
	-- a held state only adds the garbage-true failure mode. Removed.
	if ButtonAction ~= nil then
		local actions = { ButtonAction.ACTION_MAP }
		for _, a in ipairs(actions) do
			if not held and type(a) == "number" then
				for _, slot in ipairs(slots) do
					if safePressed(Input.IsActionPressed, a, slot) then
						held, via = true, "action" .. a .. "@" .. slot
						break
					end
					if safeValue(Input.GetActionValue, a, slot) then
						held, via = true, "value" .. a .. "@" .. slot
						break
					end
				end
			end
		end
	end
	-- Channel 2: raw TAB key with force=true (immune to action renumbering).
	if not held and Keyboard ~= nil then
		for _, slot in ipairs(slots) do
			if safePressed(Input.IsButtonPressed, Keyboard.KEY_TAB, slot) then
				held, via = true, "key@" .. slot
				break
			end
		end
	end
	-- Channel 3: plain 2-arg query, in case a hook rejects the 3rd argument.
	if not held and Keyboard ~= nil and Input.IsButtonPressed ~= nil then
		for _, slot in ipairs(slots) do
			local ok, res = pcall(Input.IsButtonPressed, Keyboard.KEY_TAB, slot)
			if ok and res == true then
				held, via = true, "plainkey@" .. slot
				break
			end
		end
	end

	-- Heartbeat every 60 frames, not just on an edge: a client whose TAB
	-- always reads as "not held" still leaves a trace in log.txt.
	tabLogFrames = tabLogFrames + 1
	if tabLogFrames >= 60 or held ~= tabLastHeld then
		tabLogFrames = 0
		tabLastHeld = held
		local desc = {}
		for _, s in ipairs(slots) do desc[#desc + 1] = tostring(s) end
		Isaac.DebugString(string.format(
			"[RandomDest] tab held=%s via=%s slots=%s | %s",
			tostring(held), via, table.concat(desc, ","), tabProbeLine(slots)))
	end
	return held
end

-- Centred panel shown while the map key (TAB) is held.
local function drawTabPanel()
	local main = MAIN_POOL[runInfo.mainIdx]
	if main == nil then return end
	local w = Isaac.GetScreenWidth()
	local h = Isaac.GetScreenHeight()
	local cx = w / 2
	drawCentered(tr(TXT.TargetLabel), cx, h * 0.40, 1.5, KColor(1, 1, 1, 0.9))
	drawCentered(itemName(main), cx, h * 0.47, 2.6, KColor(1, 0.85, 0.4, 1))
	drawCentered(deliLine(), cx, h * 0.56, 1.5, KColor(1, 1, 1, 0.9))
end

-- Pre-roll screen: the full reel UI is up from the moment the run starts
-- (no jarring "screen suddenly dims" transition). The reel is parked with a
-- "?" in the centre slot until the player presses the trigger key.
local function drawPending()
	local w = Isaac.GetScreenWidth()
	local h = Isaac.GetScreenHeight()
	local cx = w / 2
	local cy = h * 0.5
	drawOverlay()
	drawCentered(tr(TXT.WaitTitle), cx, h * 0.12, 2.0, KColor(1, 1, 1, 1))
	-- parked reel: side slots show the candidates (dimmed), centre stays "?"
	local len = #MAIN_POOL
	for k = -3, 3 do
		local d = math.abs(k)
		if k ~= 0 and d < 2.6 then
			local idx = ((k) % len) + 1
			local t = math.min(d / 1.6, 1)
			local scale = CONFIG.CenterScale + (CONFIG.SideScale - CONFIG.CenterScale) * t
			local alpha = (1 - 0.75 * t) * 0.5
			drawReelItem(MAIN_POOL[idx], cx + k * CONFIG.ReelSpacing, cy, scale, alpha)
		end
	end
	-- centre slot: big golden question mark, gently breathing
	local pulse = 0.7 + 0.3 * math.sin(Isaac.GetTime() / 300)
	drawCentered(tr(TXT.WaitQ), cx, cy - 20, 4.0, KColor(1, 0.85, 0.4, pulse))
	local blink = 0.55 + 0.45 * math.sin(Isaac.GetTime() / 220)
	drawCentered(trk(TXT.WaitHint), cx, h * 0.80, 1.4, KColor(1, 1, 1, blink))
end

-- ==================== Save data ====================
local function saveRun()
	mod:SaveData(string.format("%d,%d", runInfo.mainIdx, runInfo.delirium and 1 or 0))
end

local function loadRun()
	runInfo.known = false
	if Isaac.HasModData(mod) then
		local i, d = string.match(mod:LoadData(), "(%d+),(%d)")
		if i then
			runInfo.mainIdx = tonumber(i)
			runInfo.delirium = (d == "1")
			runInfo.known = true
		end
	end
end

-- ==================== Lottery ====================
local function scheduleSteps(len, startIdx, targetIdx, minSteps)
	local need = (targetIdx - startIdx) % len
	local s = need
	while s < minSteps do s = s + len end
	return s
end

-- Ease-out: fast start, slow landing.
local function spinFloat(u, totalSteps)
	if u >= 1 then return totalSteps end
	return totalSteps * (2 * u - u * u)
end

local function rollLottery()
	local rng = RNG()
	rng:SetSeed(Game():GetSeeds():GetStartSeed(), 35)

	runInfo.mainIdx = rng:RandomInt(#MAIN_POOL) + 1
	-- The Beast is the run's hard ending: once it is beaten the game goes
	-- straight to the credits, so "destination = Beast AND also Delirium" is
	-- not a real option. Skip the Delirium check entirely in that case.
	if MAIN_POOL[runInfo.mainIdx].frame == FRAMES.Beast then
		runInfo.delirium = false
	else
		runInfo.delirium = (rng:RandomInt(2) == 0)
	end
	runInfo.known = true
	saveRun()

	UI.pending = false
	UI.active = true
	UI.state = "main_spin"
	UI.elapsed = 0
	UI.lastNow = Isaac.GetTime()
	-- Start where the pre-roll screen parked the reel, so pressing the key
	-- reveals the centre "?" in place instead of shuffling the whole reel.
	-- Steps still land exactly on mainTarget, so the odds are untouched.
	UI.mainStart = 1
	UI.mainTarget = runInfo.mainIdx
	UI.mainSteps = scheduleSteps(#MAIN_POOL, UI.mainStart, UI.mainTarget, 16)
	UI.deliStart = rng:RandomInt(#DELI_POOL) + 1
	UI.deliTarget = runInfo.delirium and 1 or 2
	UI.deliSteps = scheduleSteps(#DELI_POOL, UI.deliStart, UI.deliTarget, 8)
	UI.lastReelStep = 0 -- tick sound rearms on the first real reel movement

	Isaac.DebugString(string.format("[RandomDest] main=%s delirium=%s",
		MAIN_POOL[runInfo.mainIdx].cn, tostring(runInfo.delirium)))
end

-- Diagnostics: dumps the UI state machine + the pad slot/held state.
-- Lives here (not next to padTapped) because UI is declared above: a function
-- placed before that declaration would read a *global* UI instead.
local function uiLog(tag)
	UI.padLogFrames = (UI.padLogFrames or 0) + 1
	if tag == nil and UI.padLogFrames < 60 then return end
	UI.padLogFrames = 0
	local c = padControllerIdx()
	local held, trig = "n/a", "n/a"
	local a = padActions()[1]
	if c > 0 and a ~= nil and Input ~= nil then
		if Input.IsActionPressed ~= nil then
			local ok, res = pcall(Input.IsActionPressed, a, c)
			held = ok and tostring(res) or "err"
		end
		if Input.IsActionTriggered ~= nil then
			local ok, res = pcall(Input.IsActionTriggered, a, c)
			trig = ok and tostring(res) or "err"
		end
	end
	local st = UI.active and tostring(UI.state) or (UI.pending and "pending" or "idle")
	Isaac.DebugString(string.format(
		"[RandomDest] ui slot=%s held=%s trig=%s state=%s armed=%s padArmed=%s%s",
		tostring(c), held, trig, st, tostring(UI.armed), tostring(UI.padArmed),
		tag ~= nil and (" @" .. tag) or ""))
end

-- ==================== Pad probe (diagnostics ONLY, zero logic) ====================
-- Dumps every (slot x action x method) input state so a controller test can
-- answer: which slot does the J514 build report pad input on, and does any
-- empty slot report garbage "true". Scanning empty slots is intentional here
-- -- their bogus results are exactly the data we want. Everything is pcall
-- wrapped and NOTHING here feeds back into any logic branch.
local padProbeCount = 0
local PROBE_SLOTS = { -2, 0, 1, 2, 3 }
local PROBE_ACTIONS = {
	"ACTION_MENUCONFIRM", "ACTION_SHOOTUP", "ACTION_MAP", "ACTION_MENUTAB",
}
local function padProbeAll(tag)
	padProbeCount = padProbeCount + 1
	-- 30fps: pending = 1 line / second, idle = 1 line / 4 seconds
	if (tag == "pending" and padProbeCount % 30 ~= 0)
		or (tag ~= "pending" and padProbeCount % 120 ~= 0) then
		return
	end
	if Input == nil or Input.IsActionPressed == nil then
		Isaac.DebugString("[RandomDest][padprobe] disabled (no Input API)")
		return
	end
	local acts = {}
	if ButtonAction ~= nil then
		for _, n in ipairs(PROBE_ACTIONS) do
			local v = ButtonAction[n]
			if type(v) == "number" then acts[n] = v end
		end
	end
	local parts = { "c=" .. tostring(padControllerIdx()) }
	for _, s in ipairs(PROBE_SLOTS) do
		local toks = {}
		for name, a in pairs(acts) do
			local ok1, r1 = pcall(Input.IsActionPressed, a, s)
			if ok1 and r1 == true then toks[#toks + 1] = name .. ":P" end
			local ok2, r2 = pcall(Input.IsActionTriggered, a, s)
			if ok2 and r2 == true then toks[#toks + 1] = name .. ":T" end
		end
		parts[#parts + 1] = "s" .. tostring(s) .. "="
			.. (#toks > 0 and table.concat(toks, ",") or "-")
	end
	Isaac.DebugString("[RandomDest][padprobe] " .. tag .. " " .. table.concat(parts, " "))
end

-- ==================== Pending start key ====================
-- Why this is not Input.IsButtonTriggered + a frame delay:
-- during the first seconds of a run (floor generation / fade-in) the update
-- callback does not tick reliably, so an edge-triggered press is often missed
-- entirely and the player has to press again seconds later. Instead we poll the
-- *held* state: any frame that sees the key down (after it has been seen up
-- once) starts the roll. A human press lasts several frames, so it cannot be
-- missed. The "seen released" flag replaces the old frame-delay anti-misfire:
-- a press carried over from character select is held continuously, so it never
-- arms and cannot fire the roll by accident.
local function pollPendingStart()
	if not UI.pending then return end
	if Input == nil or Input.IsButtonPressed == nil then return end
	local g = Game()
	if g ~= nil and g.IsPaused ~= nil and g:IsPaused() then return end
	uiLog()
	padProbeAll("pending")

	-- Pad A branch (independent of the keyboard logic below): edge only, armed
	-- by one clean frame first, so a pad reporting a constant trigger cannot
	-- auto-roll the screen on its own.
	if padTapped() then
		if UI.padArmed then
			Isaac.DebugString("[RandomDest] roll started by pad A")
			rollLottery()
			return
		end
	else
		UI.padArmed = true
	end

	local down = Input.IsButtonPressed(ROLL_KEY, 0)
	if not down then
		if not UI.armed then
			UI.armed = true
			Isaac.DebugString("[RandomDest] roll armed, trigger key will start the roll")
		end
	elseif UI.armed then
		uiLog("roll")
		rollLottery()
	elseif not UI.armedLogged then
		UI.armedLogged = true
		Isaac.DebugString("[RandomDest] trigger key held since run start, waiting for release")
	end
end

-- ==================== Main render ====================
local function onRender()
	loadResources()

	-- Goal panel: only while the map key (TAB) is held, outside the lottery
	if runInfo.known and not UI.active then
		padProbeAll("idle") -- diagnostics only; observes ACTION_MAP false-fire
		local g = Game()
		if g ~= nil and g:GetFrameCount() > 0 and isMapHeld() then
			drawTabPanel()
		end
	end

	-- Pre-roll screen. Polled here as well as in POST_UPDATE: if one of the
	-- two does not tick during the run-start transition, the other catches it.
	if UI.pending then
		pollPendingStart()
		drawPending() -- full reel UI from the very first frame of the run
		if UI.pending then return end -- still waiting, nothing else to draw
	end

	if not UI.active then
		UI.lastNow = Isaac.GetTime()
		return
	end

	-- Time accumulation (clamp dt so alt-tab cannot jump the animation)
	local now = Isaac.GetTime()
	local dt = now - UI.lastNow
	UI.lastNow = now
	if dt < 0 or dt > 100 then dt = 0 end
	UI.elapsed = UI.elapsed + dt

	drawOverlay()

	if UI.state == "main_spin" then
		local u = UI.elapsed / CONFIG.MainSpinMs
		if u >= 1 then
			UI.state = "main_pause"
			UI.elapsed = 0
			playTick() -- landing click: the last step never gets a tick otherwise
			drawResultScreen(TXT.DestTitle, MAIN_POOL[UI.mainTarget])
		else
			drawCentered(tr(TXT.DestRolling),
				Isaac.GetScreenWidth() / 2, Isaac.GetScreenHeight() * 0.12,
				2.0, KColor(1, 1, 1, 1))
			local p = spinFloat(u, UI.mainSteps)
			drawReel(MAIN_POOL, UI.mainStart, p)
			tickReel(math.floor(p))
		end

	elseif UI.state == "main_pause" then
		drawResultScreen(TXT.DestTitle, MAIN_POOL[UI.mainTarget])
		if UI.elapsed >= CONFIG.MainPauseMs then
			UI.elapsed = 0
			if MAIN_POOL[UI.mainTarget].frame == FRAMES.Beast then
				-- Beast ends the run; no Delirium reel to show.
				UI.state = "final"
				UI.finalFrames = 0
			else
				UI.state = "deli_spin"
				UI.lastReelStep = 0 -- rearm tick sound for the delirium reel
			end
		end

	elseif UI.state == "deli_spin" then
		local u = UI.elapsed / CONFIG.DeliSpinMs
		if u >= 1 then
			UI.state = "deli_pause"
			UI.elapsed = 0
			playTick() -- landing click
			drawResultScreen(TXT.DeliTitle, DELI_POOL[UI.deliTarget])
		else
			drawCentered(tr(TXT.DeliRolling),
				Isaac.GetScreenWidth() / 2, Isaac.GetScreenHeight() * 0.12,
				2.0, KColor(1, 1, 1, 1))
			local p = spinFloat(u, UI.deliSteps)
			drawReel(DELI_POOL, UI.deliStart, p)
			tickReel(math.floor(p))
		end

	elseif UI.state == "deli_pause" then
		drawResultScreen(TXT.DeliTitle, DELI_POOL[UI.deliTarget])
		if UI.elapsed >= CONFIG.DeliPauseMs then
			UI.state = "final"
			UI.elapsed = 0
			UI.finalFrames = 0
		end

	elseif UI.state == "final" then
		drawFinal()
		UI.finalFrames = (UI.finalFrames or 0) + 1
		-- Pad: ignore triggers for the first frames so a pad that reports a
		-- constant trigger cannot dismiss the result screen instantly (which
		-- looked like "the UI never shows up" to pad subscribers).
		local padClose = padTapped() and UI.finalFrames > 30
		if Input.IsButtonTriggered(ROLL_KEY, 0) or padClose then
			uiLog("dismiss")
			UI.active = false
			UI.state = "idle"
			UI.finalFrames = 0
			Isaac.DebugString("[RandomDest] dismissed")
		end
	end
end

-- ==================== Callbacks ====================
mod:AddCallback(ModCallbacks.MC_POST_GAME_STARTED, function(_, isContinued)
	UI.active = false
	UI.state = "idle"
	UI.pending = false
	UI.armed = false
	UI.armedLogged = false
	UI.padArmed = false
	UI.padLogFrames = 0
	UI.finalFrames = 0
	loadResources() -- load the font as early as possible so failures show up in the log
	if isContinued then
		loadRun()
		Isaac.DebugString("[RandomDest] continued, kept idx=" .. runInfo.mainIdx)
	else
		-- Do NOT roll automatically: the pre-roll screen (reel with "?" parked
		-- in the centre) stays up until the player presses the trigger key.
		runInfo.known = false
		UI.pending = true
		Isaac.DebugString("[RandomDest] new run, waiting for the trigger key to roll")
	end
end)

-- Player-triggered roll + input lock while the lottery UI is up.
-- The pre-roll screen covers the whole screen too, so controls are locked
-- during pending as well (walking under the dim overlay would be pointless).
-- MC_INPUT_ACTION is deliberately NOT used here (returning false is unsafe in REP+).
mod:AddCallback(ModCallbacks.MC_POST_UPDATE, function()
	if UI.pending then
		pollPendingStart() -- no frame delay: fires as soon as the key is seen down
		local pl = Isaac.GetPlayer(0)
		if pl ~= nil then
			pl.ControlsCooldown = math.max(pl.ControlsCooldown, 5)
		end
		return
	end

	if not UI.active then return end
	local p = Isaac.GetPlayer(0)
	if p ~= nil then
		p.ControlsCooldown = math.max(p.ControlsCooldown, 5)
	end
end)

mod:AddCallback(ModCallbacks.MC_POST_RENDER, onRender)

-- ==================== Phase 2: Mother route doors ====================
-- If the rolled destination is Mother, every alt-path entry door unlocks for
-- free the moment it spawns: no key for Downpour/Dross, no bombs for
-- Mines/Ashpit, no hearts for Mausoleum/Gehenna. Door handling mirrors
-- Reverie's "Sanctuary Keys" trinket ("opens the doors towards Downpour,
-- Mines, Mausoleum"):
--   room:GetDoor(slot) -> IsLocked()
--   -> TargetRoomIndex == GridRooms.ROOM_SECRET_EXIT_IDX
--   -> door:TryUnlock(player, force = true)
-- The flesh door in Mausoleum II (post-quest Mom's Heart) is also a secret exit
-- door (per StageAPI), so alt stage 6 is excluded -- the knife quest itself is
-- NOT bypassed.
local PHASE2_ENABLED = true

local SECRET_EXIT_IDX = (type(GridRooms) == "table" and GridRooms.ROOM_SECRET_EXIT_IDX) or nil
local NUM_DOOR_SLOTS  = (type(DoorSlot)  == "table" and DoorSlot.NUM_DOOR_SLOTS)  or 8

-- StageType numeric values (kept numeric so we never depend on enum presence)
local ST_ORIGINAL, ST_WOTL, ST_AFTERBIRTH = 0, 1, 2
local ST_REPENTANCE, ST_REPENTANCE_B = 4, 5
local MAIN_STAGE_TYPES = {
	[ST_ORIGINAL] = true, [ST_WOTL] = true, [ST_AFTERBIRTH] = true,
}
local ALT_STAGE_TYPES = {
	[ST_REPENTANCE] = true, [ST_REPENTANCE_B] = true,
}

-- Can this floor's boss room spawn an alt-path entry door?
--   main path  stage 1..5  -> Downpour/Dross, Mines/Ashpit, Mausoleum doors
--   alt path   stage 1..4  -> Downpour/Dross II -> Mines, Mines/Ashpit II -> Mausoleum
--
-- The alt range is 1..4 rather than just {2, 4} because of Curse of the
-- Labyrinth (XL floor): it merges a chapter's two floors into one, and
-- GetStage() then reports the FIRST floor's number -- Downpour I+II reports 1,
-- Mines I+II reports 3. Downpour I and Mines I have no alt door of their own,
-- so widening the range costs nothing and makes XL floors work.
-- (Pattern confirmed by cuerlib/stages.lua, stageapi/customstage.lua and
--  reverie/th17/pegasus.lua: "stage == N_2 or (stage == N_1 and XL)".)
--
-- Alt stages 5 / 6 (Mausoleum / Gehenna) stay excluded on purpose: their doors
-- are the knife-puzzle door and the flesh door, which must stay shut.
local function floorHasAltDoor(stage, stageType)
	if MAIN_STAGE_TYPES[stageType] then
		return stage >= 1 and stage <= 5
	elseif ALT_STAGE_TYPES[stageType] then
		return stage >= 1 and stage <= 4
	end
	return false
end

local function isSecretExitDoor(door)
	if SECRET_EXIT_IDX ~= nil and door.TargetRoomIndex == SECRET_EXIT_IDX then
		return true
	end
	return door.TargetRoomType == RoomType.ROOM_SECRET_EXIT
end

local function isMotherRoute()
	if not runInfo.known then return false end
	local main = MAIN_POOL[runInfo.mainIdx]
	if main == nil or main.frame ~= FRAMES.Mother then return false end
	local g = Game()
	return g ~= nil and not g:IsGreedMode()
end

mod:AddCallback(ModCallbacks.MC_POST_UPDATE, function()
	if not PHASE2_ENABLED then return end
	if not isMotherRoute() then return end

	local g = Game()
	local room = g:GetRoom()
	if room == nil or room:GetType() ~= RoomType.ROOM_BOSS then return end
	local level = g:GetLevel()
	if level == nil or not floorHasAltDoor(level:GetStage(), level:GetStageType()) then return end

	local player = nil
	pcall(function() player = Isaac.GetPlayer() end)
	if player == nil then return end

	for slot = 0, NUM_DOOR_SLOTS - 1 do
		local ok, door = pcall(function() return room:GetDoor(slot) end)
		if ok and door ~= nil and door:IsLocked() and isSecretExitDoor(door) then
			local unlocked = false
			pcall(function()
				unlocked = door:TryUnlock(player, true)
			end)
			if unlocked ~= false then
				Isaac.DebugString(string.format(
					"[RandomDest] Mother route: secret exit door opened (stage %d, type %d, slot %d)",
					level:GetStage(), level:GetStageType(), slot))
			end
		end
	end
end)

-- ==================== Phase 3: Mega Satan route access ====================
-- The Golden Gate sits in the STARTING ROOM of the Chest / Dark Room
-- (chapter 6, LevelStage.STAGE6 -> GetStage() == 10), NOT in Sheol/Cathedral:
--   中文维基: "超级撒但只会出现于玩具箱或暗室初始房间上方的金色大门内"
--   wiki:     "Mega Satan is located behind the Golden Gate at the starting
--              room of the Chest and the Dark Room."
-- Collecting both Key Pieces merges them into the completed key, which the game
-- spends automatically "upon entering The Chest or the Dark Room". The pieces
-- are normally farmed by bombing Angel Statues for Uriel / Gabriel, which a run
-- is never guaranteed to see -- so they are granted on entering chapter 6, and
-- re-checked every room / every later floor so a dice room can never strand it.
--
-- Belt and braces: if the gate is somehow still locked after the grant (the
-- auto-use only fires on floor entry), the golden gate is force-unlocked too.
--
-- NOTE: the gate only spawns at all once "The Angels Await" is unlocked
-- (??? or The Lamb defeated in an earlier run). That is a save-file unlock this
-- mod cannot grant -- check the mod menu if the door never appears.
local PHASE3_ENABLED = true

local MEGA_SATAN_STAGE = (type(LevelStage) == "table" and LevelStage.STAGE6) or 10
local KEY_PIECE_1 = (type(CollectibleType) == "table" and CollectibleType.COLLECTIBLE_KEY_PIECE_1) or 238
local KEY_PIECE_2 = (type(CollectibleType) == "table" and CollectibleType.COLLECTIBLE_KEY_PIECE_2) or 239
local MEGA_SATAN_IDX = (type(GridRooms) == "table" and GridRooms.ROOM_MEGA_SATAN_IDX) or -3

local function isMegaSatanRoute()
	if not runInfo.known then return false end
	local main = MAIN_POOL[runInfo.mainIdx]
	if main == nil or main.frame ~= FRAMES.MegaSatan then return false end
	local g = Game()
	return g ~= nil and not g:IsGreedMode()
end

local function grantKeyPieces()
	if not PHASE3_ENABLED then return end
	if not isMegaSatanRoute() then return end

	local g = Game()
	if g == nil then return end
	local level = g:GetLevel()
	if level == nil or level:GetStage() < MEGA_SATAN_STAGE then return end

	local player = nil
	pcall(function() player = Isaac.GetPlayer() end)
	if player == nil then return end

	for _, id in ipairs({ KEY_PIECE_1, KEY_PIECE_2 }) do
		local has = false
		pcall(function() has = player:HasCollectible(id) end)
		if not has then
			-- firstTime = false: silent, does not pollute the item pool /
			-- collection marks and shows no pickup popup.
			pcall(function() player:AddCollectible(id, 0, false) end)
			Isaac.DebugString(string.format(
				"[RandomDest] Mega Satan route: granted key piece %d (stage %d)",
				id, level:GetStage()))
		end
	end
end

local function isMegaSatanDoor(door)
	return MEGA_SATAN_IDX ~= nil and door.TargetRoomIndex == MEGA_SATAN_IDX
end

-- Per-frame gatekeeper on chapter 6+:
--   * gate still locked -> force TryUnlock, and make sure the pieces are held
--     so the game's own "open on floor entry" logic can also fire.
--   * gate already open -> remove the pieces again. Their only purpose is this
--     one door, so once it is open they are pure HUD clutter (screenshot:
--     player standing in an opened Chest start room still wearing the key).
--     Re-locking is impossible for an opened door; a Forget Me Now / I AM
--     ERROR floor reset re-locks the gate, but then the locked branch below
--     re-grants the pieces on the next tick.
local function megaSatanTick()
	if not PHASE3_ENABLED then return end
	if not isMegaSatanRoute() then return end

	local g = Game()
	if g == nil then return end
	local level = g:GetLevel()
	if level == nil or level:GetStage() < MEGA_SATAN_STAGE then return end
	local room = g:GetRoom()
	if room == nil then return end

	local player = nil
	pcall(function() player = Isaac.GetPlayer() end)
	if player == nil then return end

	local lockedDoor, gateOpen = nil, false
	for slot = 0, NUM_DOOR_SLOTS - 1 do
		local ok, door = pcall(function() return room:GetDoor(slot) end)
		if ok and door ~= nil and isMegaSatanDoor(door) then
			if door:IsLocked() then lockedDoor = door else gateOpen = true end
		end
	end

	if lockedDoor ~= nil then
		-- Make sure the pieces are held (the game auto-opens on floor entry),
		-- and force TryUnlock as a fallback for the timing edge case.
		grantKeyPieces()
		pcall(function() lockedDoor:TryUnlock(player, true) end)
	elseif gateOpen then
		for _, id in ipairs({ KEY_PIECE_1, KEY_PIECE_2 }) do
			local has = false
			pcall(function() has = player:HasCollectible(id) end)
			if has then
				pcall(function() player:RemoveCollectible(id) end)
				Isaac.DebugString(string.format(
					"[RandomDest] Mega Satan route: gate open, removed key piece %d", id))
			end
		end
	end
end

mod:AddCallback(ModCallbacks.MC_POST_NEW_LEVEL, grantKeyPieces)
mod:AddCallback(ModCallbacks.MC_POST_NEW_ROOM, grantKeyPieces)
mod:AddCallback(ModCallbacks.MC_POST_UPDATE, megaSatanTick)

-- ==================== Easter egg: the "I Found Pills" pill ====================
-- Pill effect 8 ("I Found Pills" / 我找到枚怪药) is the vanilla no-effect pill.
-- We hijack its on-use banner and show our own text instead.
-- Game():GetHUD():ShowItemText() is the same API cuerlib and StageAPI use for
-- their custom banners. Renaming the pill inside the inventory / pill HUD would
-- require overriding the vanilla id 8 entry in pocketitems.xml, which is not
-- documented and can corrupt the pill pool, so banner-only is the safe route.
local EGG_ENABLED = true
local EGG_PILL = (type(PillEffect) == "table" and PillEffect.PILLEFFECT_I_FOUND_PILLS) or 8

-- >>> 想改成什么就改这四行 <<<
local EGG_NAME_CN = "智力上升"
local EGG_DESC_CN = "我觉得聪明的人不需要这个（彩蛋）"
local EGG_NAME_EN = "Intelligence Up"
local EGG_DESC_EN = "Smart people don't need this (Easter Egg)"

-- The banner is rendered with the game HUD font, which has no CJK glyphs on
-- non-Chinese clients -- Chinese text shows up as blank slots there (tested
-- 2026-10-20). So pick the copy by the game's own language setting instead
-- of by our bundled font: Chinese client -> Chinese, everything else -> the
-- English copy. Same detection EID uses (Options.Language, "zh" = Chinese).
local function eggNameDesc()
	if type(Options) == "table" and Options.Language == "zh" then
		return EGG_NAME_CN, EGG_DESC_CN
	end
	return EGG_NAME_EN, EGG_DESC_EN
end

-- Show ours one frame after the game's own banner so it wins the HUD slot.
local eggFrames = 0

mod:AddCallback(ModCallbacks.MC_USE_PILL, function(_, effect)
	if not EGG_ENABLED then return end
	if effect ~= EGG_PILL then return end
	eggFrames = 2
end, EGG_PILL)

mod:AddCallback(ModCallbacks.MC_POST_UPDATE, function()
	if eggFrames <= 0 then return end
	eggFrames = eggFrames - 1
	if eggFrames > 0 then return end
	pcall(function()
		local name, desc = eggNameDesc()
		Game():GetHUD():ShowItemText(name, desc)
		Isaac.DebugString("[RandomDest] easter egg pill used: " .. name)
	end)
end)

-- Build marker: printed once when THIS main.lua finishes loading. Isaac reads
-- mod lua only at process startup -- editing the file while the game runs (or
-- going back to the main menu) does NOT reload it. If log.txt has no
-- "[RandomDest] BUILD ..." line, the game is still running an older copy.
Isaac.DebugString("[RandomDest] BUILD tabfix2-20261206a loaded")
