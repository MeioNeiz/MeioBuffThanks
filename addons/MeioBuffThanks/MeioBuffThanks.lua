-- MeioBuffThanks: another player's long buff on you (Fortitude, Mark of the Wild, Kings...) gets
-- a whisper and/or a /thank emote, with a random line from MeioBuffThanksDB.messages.
--
-- No combat log on Forever: the caster comes from C_UnitAuras.GetAuraCasterGUID (Forever
-- only), which names strangers too. sourceUnit is the fallback, but it's only set when the
-- caster has a unit token (group, target, mouseover, a shown nameplate). Aura fields can be
-- secret in combat: those buffs are thanked after the fight instead, from a scan of buffs
-- applied since it started. No SAY: outside instances it needs a key press.

local ADDON, ns = ...
local issecret = issecretvalue or function() return false end
local canaccess = canaccessvalue or function() return true end

-- seconds before thanking: gathers several buffs from one caster into one line, and a
-- random wait reads like a person typing (players mute instant, bot-like thanks)
local WAIT_MIN, WAIT_MAX = 2, 6
local RETRY, TRIES = 5, 6  -- chat lockdown (boss fights): wait up to 30 s, then drop it

ns.DEFAULT_MESSAGES = {
    "Thanks {name}!",
    "Thanks for the {spell}, {name}.",
    "Cheers {name}, much appreciated.",
    "Ty for the {spell}, {name}.",
    "Thanks {name}, that'll come in handy.",
    "Cheers for the {spell}, {name}.",
}

local DEFAULTS = { enabled = true, whisper = true, emote = false, group = false,
    later = false, minMinutes = 5, cooldown = 15 }

local db
local pending = {}
local lastLine

local function Say(msg) print("|cffb090ffMeioBuffThanks:|r " .. msg) end
ns.Say = Say

local function Readable(v) return v ~= nil and not issecret(v) and canaccess(v) end

-- a unit query that may answer a secret, or error on a stale token: nil unless plain
local function Ask(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok and Readable(v) then return v end
end

-- whisper address (Name-Realm when from another realm) and the name to put in the line
local function Names(ok, name, realm)
    if not ok or not Readable(name) or type(name) ~= "string" then return end
    if name == "" or name == UNKNOWNOBJECT then return end
    if Readable(realm) and type(realm) == "string" and realm ~= "" then
        return name .. "-" .. realm, name
    end
    return name, name
end

-- a group member whose GUID can't be read counts as one: never whisper the group by mistake
local function InGroup(guid)
    if not IsInGroup() then return false end
    local raid = IsInRaid()
    for i = 1, GetNumGroupMembers() do
        local unit = raid and "raid" .. i or "party" .. i
        local ok, g = pcall(UnitGUID, unit)
        if not ok or (g ~= nil and not Readable(g)) or g == guid then return true end
    end
    return false
end

local function CasterByGUID(a)
    local get = C_UnitAuras and C_UnitAuras.GetAuraCasterGUID
    if not get or not UnitNameFromGUID or not Readable(a.auraInstanceID) then return end
    local guid = Ask(get, "player", a.auraInstanceID)
    if type(guid) ~= "string" or not guid:match("^Player%-") then return end
    if guid == Ask(UnitGUID, "player") then return end
    if not db.group and InGroup(guid) then return end
    return Names(pcall(UnitNameFromGUID, guid))
end

local function CasterByUnit(a)
    local unit = a.sourceUnit
    if not Readable(unit) or type(unit) ~= "string" then return end
    if not Ask(UnitIsPlayer, unit) or Ask(UnitIsUnit, unit, "player") ~= false then return end
    if not db.group and (Ask(UnitInParty, unit) or Ask(UnitInRaid, unit)) then return end
    return Names(pcall(UnitName, unit))
end

-- whisper address and short name of the player behind a long helpful buff, else nil
local function Caster(a)
    if not Readable(a) or type(a) ~= "table" or not Readable(a.isHelpful) or not a.isHelpful then return end
    local d = a.duration
    if not Readable(d) or type(d) ~= "number" or d < db.minMinutes * 60 then return end
    local full, short = CasterByGUID(a)
    if full then return full, short end
    return CasterByUnit(a)
end

-- an update is a rebuff only if the aura was (re)applied just now; updates also fire for
-- stacks and other changes
local function Refreshed(id)
    local get = C_UnitAuras and C_UnitAuras.GetAuraDataByAuraInstanceID
    if not get or not Readable(id) then return end
    local a = Ask(get, "player", id)
    if not a or type(a) ~= "table" then return end
    local d, e = a.duration, a.expirationTime
    if not Readable(d) or not Readable(e) or type(d) ~= "number" or type(e) ~= "number" then return end
    if d > 0 and math.abs(GetTime() - (e - d)) <= 1.5 then return a end
end

-- {spell} as players type it: "Thanks for the Fort". Keyed by the client's own names for
-- these spells (ranks share a name), so it works in every language
local SHORT_IDS = {
    Fort = { 1243, 21562 }, Spirit = { 14752, 27681 }, ["Shadow Prot"] = { 976, 27683 },
    Int = { 1459, 23028 }, Mark = { 1126, 21849 }, Amplify = { 1008 }, Dampen = { 604 },
    Might = { 19740, 25782 }, Wisdom = { 19742, 25894 }, Kings = { 20217, 25898 },
    Salv = { 1038, 25895 }, Light = { 19977, 25890 }, Sanctuary = { 20911, 25899 },
}
local SHORT
function ns.Short(spell)
    if not SHORT then
        SHORT = {}
        for short, ids in pairs(SHORT_IDS) do
            for _, id in ipairs(ids) do
                local name = C_Spell.GetSpellName(id)
                if name then SHORT[name] = short end
            end
        end
    end
    if SHORT[spell] then return SHORT[spell] end
    local blessing = spell:match("^Greater Blessing of (.+)$")
        or spell:match("^Blessing of (.+)$")
    if blessing == "Salvation" then return "Salv" end
    return blessing or spell
end

local function Join(list)
    if #list == 1 then return list[1] end
    return table.concat(list, ", ", 1, #list - 1) .. " and " .. list[#list]
end

function ns.Fill(line, name, spell)
    return (line:gsub("{(%a+)}", function(key)
        key = key:lower()
        if key == "name" then return name elseif key == "spell" then return spell end
    end))
end

-- this character's own lines if it has any, else the shared ones
function ns.Messages()
    local own = MeioBuffThanksCharDB.messages
    return own or db.messages
end

-- never the same line twice running
function ns.PickLine(lines)
    lines = lines or ns.Messages()
    if #lines <= 1 then return lines[1] end
    local i
    repeat i = math.random(#lines) until i ~= lastLine
    lastLine = i
    return lines[i]
end

local function Lockdown()
    local check = C_ChatInfo and C_ChatInfo.InChatMessagingLockdown
    if not check then return false end
    local ok, v = pcall(check)
    return not ok or not Readable(v) or v and true or false
end

local function OnCooldown(full)
    local last = db.thanked[full]
    return last and time() - last < db.cooldown * 60
end

local function Flush(full)
    local p = pending[full]
    if not p or not db.enabled or OnCooldown(full) then
        pending[full] = nil
        return
    end
    if Lockdown() then
        p.tries = p.tries + 1
        if p.tries > TRIES then pending[full] = nil return end
        C_Timer.After(RETRY, function() Flush(full) end)
        return
    end
    pending[full] = nil
    db.thanked[full] = time()
    local line = db.whisper and ns.PickLine()
    if line then
        C_ChatInfo.SendChatMessage(ns.Fill(line, p.short, Join(p.spells)), "WHISPER", nil, full)
    end
    if db.emote then C_ChatInfo.PerformEmote("THANK", full) end
end

local function Thank(auras)
    for _, a in ipairs(auras) do
        local full, short = Caster(a)
        if full and not OnCooldown(full) then
            local spell = Readable(a.name) and ns.Short(a.name) or "buff"
            local p = pending[full]
            if not p then
                p = { short = short, spells = {}, tries = 0 }
                pending[full] = p
                local wait = WAIT_MIN + math.random() * (WAIT_MAX - WAIT_MIN)
                C_Timer.After(wait, function() Flush(full) end)
            end
            if not tContains(p.spells, spell) then table.insert(p.spells, spell) end
        end
    end
end

-- set while in a fight; seen: [auraInstanceID] = expirationTime of buffs whose caster could be
-- read in it, thanked or left out then, so the scan after it skips them
local fightStart
local seen = {}

local function Expires(a)
    return canaccess(a.expirationTime) and tonumber(a.expirationTime) or 0
end

local function MarkSeen(auras)
    if not fightStart then return end
    local get = C_UnitAuras and C_UnitAuras.GetAuraCasterGUID
    for _, a in ipairs(auras) do
        if Readable(a) and type(a) == "table" and Readable(a.auraInstanceID)
            and (Readable(a.sourceUnit) or get and Ask(get, "player", a.auraInstanceID)) then
            seen[a.auraInstanceID] = Expires(a)
        end
    end
end

local function OnAura(info)
    -- switched off in a fight: buffs so far stay unthanked when it is switched on again
    if fightStart and not (db.enabled and db.later) then fightStart = GetTime() + 1.5 end
    if not db.enabled or not Readable(info) or type(info) ~= "table" then return end
    local full, added, updated = info.isFullUpdate, info.addedAuras, info.updatedAuraInstanceIDs
    if issecret(full) or not canaccess(full) or full then return end
    if Readable(added) and type(added) == "table" then
        Thank(added)
        MarkSeen(added)
    end
    if Readable(updated) and type(updated) == "table" then
        local refreshed = {}
        for _, id in ipairs(updated) do refreshed[#refreshed + 1] = Refreshed(id) end
        Thank(refreshed)
        MarkSeen(refreshed)
    end
end

-- buffs cast on you in a fight were secret then; once it ends they read plainly
local function ThankLater(since)
    if not db.enabled or not db.later then
        wipe(seen)
        return
    end
    if Ask(UnitAffectingCombat, "player") ~= false then
        fightStart = math.min(fightStart or since, since)
        return
    end
    local get = C_UnitAuras and C_UnitAuras.GetAuraDataByIndex
    if not get then return end
    local found = {}
    for i = 1, 40 do
        local ok, a = pcall(get, "player", i, "HELPFUL")
        if not ok or a == nil then break end
        if Readable(a) and type(a) == "table" then
            local d = canaccess(a.duration) and tonumber(a.duration) or 0
            local e = Expires(a)
            local known = Readable(a.auraInstanceID) and seen[a.auraInstanceID]
            if d > 0 and e - d >= since - 1 and not (known and math.abs(known - e) < 1) then
                found[#found + 1] = a
            end
        end
    end
    wipe(seen)
    Thank(found)
end

local function Prune()
    local now = time()
    for name, at in pairs(db.thanked) do
        if now - at > db.cooldown * 60 then db.thanked[name] = nil end
    end
end

local function Init()
    MeioBuffThanksDB = MeioBuffThanksDB or {}
    db = MeioBuffThanksDB
    for k, v in pairs(DEFAULTS) do if db[k] == nil then db[k] = v end end
    if type(db.messages) ~= "table" then db.messages = CopyTable(ns.DEFAULT_MESSAGES) end
    db.thanked = db.thanked or {}
    ns.db = db
    MeioBuffThanksCharDB = MeioBuffThanksCharDB or {}
    if type(MeioBuffThanksCharDB.messages) ~= "table" then MeioBuffThanksCharDB.messages = nil end
    Prune()
end

------------------------------------------------------------------------------- commands

local function OnOff(v) return v and "|cff80ff80on|r" or "|cffff8080off|r" end
local function Cmd(text) return "|cffffd100" .. text .. "|r" end

local TOGGLES = {
    whisper = "Whisper a thank you line",
    emote = "/thank emote at them",
    group = "Also thank party and raid members",
    later = "Thank after a fight: buffs the game hid during it",
}

local function Help()
    Say("thanks players who buff you, with a whisper or an emote")
    local function Line(cmd, text) print("  " .. Cmd(cmd) .. " - " .. text) end
    Line("/buffthanks on||off", "all of it (now " .. OnOff(db.enabled) .. ")")
    for _, key in ipairs({ "whisper", "emote", "group", "later" }) do
        Line("/buffthanks " .. key .. " on||off",
            TOGGLES[key] .. " (now " .. OnOff(db[key]) .. ")")
    end
    Line("/buffthanks messages",
        "edit your thank you lines (shared, or this character's own)")
    Line("/buffthanks test", "show a random line, filled in, here (sends nothing)")
    print("  Settings: Esc > Options > AddOns > MeioBuffThanks ("
        .. Cmd("/buffthanks settings") .. ")")
end

function ns.Test(lines)
    local line = ns.PickLine(lines)
    if not line then Say("no messages yet: /buffthanks messages") return end
    local fort = ns.Short(C_Spell.GetSpellName(1243) or "Power Word: Fortitude")
    Say("would whisper: " .. ns.Fill(line, "Ancuta", fort))
end

SLASH_MEIOBUFFTHANKS1 = "/buffthanks"
SlashCmdList.MEIOBUFFTHANKS = function(msg)
    local cmd, arg = strtrim(msg or ""):lower():match("^(%S*)%s*(.-)$")
    if cmd == "" or cmd == "settings" or cmd == "options" then
        if not ns.OpenSettings() then Help() end
    elseif cmd == "help" or cmd == "?" then
        Help()
    elseif cmd == "on" or cmd == "off" then
        db.enabled = cmd == "on"
        Say("thanking buffers " .. OnOff(db.enabled))
    elseif TOGGLES[cmd] and (arg == "on" or arg == "off") then
        db[cmd] = arg == "on"
        Say(TOGGLES[cmd] .. ": " .. OnOff(db[cmd]))
    elseif cmd == "messages" then
        ns.OpenMessages()
    elseif cmd == "test" then
        ns.Test()
    elseif TOGGLES[cmd] then
        Say(('"%s" needs on or off'):format(cmd))
        Help()
    else
        Say(('unknown command "%s"'):format(cmd))
        Help()
    end
end

function MeioBuffThanks_OnAddonCompartmentClick()
    if not ns.OpenSettings() then Help() end
end

local f = CreateFrame("Frame")
f:RegisterEvent("ADDON_LOADED")
f:RegisterUnitEvent("UNIT_AURA", "player")
f:RegisterEvent("PLAYER_REGEN_DISABLED")
f:RegisterEvent("PLAYER_REGEN_ENABLED")
f:SetScript("OnEvent", function(_, event, arg1, arg2)
    if event == "ADDON_LOADED" then
        if arg1 == ADDON then Init() end
    elseif event == "PLAYER_REGEN_DISABLED" then
        fightStart = fightStart or GetTime()
    elseif event == "PLAYER_REGEN_ENABLED" then
        local since = fightStart
        fightStart = nil
        if since and db then C_Timer.After(1, function() ThankLater(since) end) end
    elseif db then
        OnAura(arg2)
    end
end)
