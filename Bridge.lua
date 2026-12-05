-- ============================================================
-- Bridge.lua  —  MBOT bridge / playerbot protocol layer.
--
-- Owns the handshake, debounced sync, no-bridge whisper discovery,
-- linked-account fetch, inventory fetch, quest fetch, the event
-- handler that parses ROSTER~ / DETAIL~ / STATE~ / INV_* / QUESTS_*
-- addon messages plus the co?/nc? whisper replies, and the item-link
-- cleaning helper used before sending links over bot commands.
-- ============================================================
local NS = CleanBotNS

-- URL-decode a percent-encoded string (e.g. quest names from the bridge).
-- Converts %XX hex sequences to their ASCII characters.
---@param s string  Percent-encoded string.
---@return string   The decoded string.
local function CB_UrlDecode(s)
    return (s:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

-- Returns the clean API item link for a raw item link (which may carry color
-- codes and extra enchant/gem fields that confuse the server-side parser).
-- Strips to the item ID and re-fetches a canonical link from the client cache via
-- GetItemInfo, falling back to the raw link on a cache miss.
-- Use this before sending any item link over a bot command (give/equip/etc.).
---@param rawLink string  The raw item link (may carry extra fields).
---@return string         The canonical client-cache link, or rawLink on a cache miss.
NS.CB_CleanItemLink = function(rawLink)
    local itemId = strmatch(rawLink, "item:(%d+)")
    local _, apiLink = GetItemInfo(tonumber(itemId) or 0)
    return apiLink or rawLink
end

-- Numeric class ids as sent in ROSTER~ records (Player::getClass()); 10 is unused.
-- Exported: ALT_ROSTER_ENTRY rows carry the same numbering (AltArmy.lua).
local CLASS_ID_TOKENS = {
    [1] = "WARRIOR", [2] = "PALADIN", [3] = "HUNTER",  [4] = "ROGUE",   [5] = "PRIEST",
    [6] = "DEATHKNIGHT", [7] = "SHAMAN", [8] = "MAGE", [9] = "WARLOCK", [11] = "DRUID",
}
NS.CLASS_ID_TOKENS = CLASS_ID_TOKENS

-- ============================================================
-- Bot discovery / roster helpers
-- These support bot identification and class resolution during the
-- handshake and STATE~ packet handling below, so they live alongside the
-- discovery state and probing logic. Called at event time, so they may
-- reference helpers defined in earlier-loading files (CB_GroupInfo).
-- ============================================================

-- Tests whether a unit token belongs to a tracked playerbot.
---@param unit string  Unit token to test (e.g. "party1").
---@return boolean      Whether the unit is a tracked playerbot.
NS.CleanBot_IsBot = function(unit)
    local name = UnitName(unit)
    if not name then return false end
    if CleanBot_PartyBots[strlower(name)] then return true end
    return false
end

-- Returns the group unit id ("partyN" or "raidN") whose name matches, or nil.
-- Walks the raid roster when in a raid, the party roster otherwise.
---@param name string  Character name to locate in the party/raid.
---@return string|nil   The matching unit token (e.g. "party2" / "raid5"), or nil.
NS.CB_FindPartyUnit = function(name)
    local prefix, n = NS.CB_GroupInfo()
    for i = 1, n do
        local unit = prefix .. i
        if UnitName(unit) == name then return unit end
    end
    return nil
end

-- Resolves a bot's class token from the live party roster (authoritative),
-- falling back to the supplied value (or WARRIOR) when the unit isn't found.
---@param name     string  Character name to resolve the class for.
---@param fallback string? Class token to return when resolution fails.
---@return string|nil       The resolved class token, or fallback.
NS.CB_ResolveClass = function(name, fallback)
    local unit = NS.CB_FindPartyUnit(name)
    if unit then
        local _, class = UnitClass(unit)
        if class then return class end
    end
    return fallback or "WARRIOR"
end

-- ============================================================
-- Bridge / handshake state
-- ============================================================
NS.lastRawStates = nil
NS.lastHelloAck  = nil
NS.bridgeReady   = false

-- Bridge availability: "unknown" until detection resolves, then "present"
-- (HELLO_ACK received) or "absent" (detection timed out). Drives whether
-- strategy reads use GET~STATES (bridge) or co?/nc? whispers (no bridge).
NS.bridgeState   = "unknown"
NS.probed        = {}   -- name-key -> true: party member already probed for bot-hood
NS.awaitingProbe = {}   -- name-key -> true: probe co? sent, awaiting a "Strategies:" reply

-- Debug overrides — both are nil/false by default and are toggled via /cbdebug.
-- nil = auto (follow real handshake); "present" or "absent" = forced override.
NS.debugBridgeOverride = nil   ---@type string|nil
-- When true, CB_SendBotCommand prints commands to chat instead of sending them.
NS.debugSimulate       = false ---@type boolean
-- When true, strategy toggles log any optimistic-vs-actual mismatch after the
-- authoritative state comes back (see CB_SendStrategyToggle / CB_VerifyStrategyExpect).
NS.debugVerify         = false ---@type boolean

-- No-bridge login gating: on a fresh login (not a /reload) bots may not be
-- online yet, so we block CB_ProbePartyForBots until bridge detection resolves.
-- Once it does, the probe sweep runs and a not-yet-ready bot is caught later via
-- its readiness whisper (see NS.joinCandidates).
NS.loginPhaseActive = false  -- true only on fresh login, cleared when detection resolves

-- Re-probe candidates: members CB_ProbePartyForBots has probed but not yet confirmed. If that
-- probe goes unanswered because the bot was still loading, its later readiness whisper re-probes
-- it (the greeting branch in CHAT_MSG_WHISPER). The fast path there uses a LIVE group check plus
-- "not probed", so the first greeting from a freshly-joined member triggers immediately without
-- any pre-set flag; this set only covers the re-probe-after-unanswered case. Cleared on the
-- re-probe / on confirmation / on leaving, so a chatty human gets at most one stray probe.
NS.joinCandidates   = {}     -- name-key -> display-name: probed, awaiting a re-probe if unanswered

-- ============================================================
-- Linked accounts  (populated by .playerbots account linkedAccounts)
-- ============================================================
NS.linkedAccounts            = {}
NS.awaitingLinkedAccounts    = false  -- true = waiting for "Linked accounts:" header
NS.collectingLinkedAccounts  = false  -- true = reading "- NAME" lines

NS.CleanBot_FetchLinkedAccounts = function()
    NS.linkedAccounts           = {}
    NS.awaitingLinkedAccounts   = true
    NS.collectingLinkedAccounts = false
    SendChatMessage(".playerbots account linkedAccounts", "SAY")
end

-- ============================================================
-- Debounced bridge sync + UI refresh
-- ============================================================
NS.syncPending = false

-- No-bridge discovery: whisper "co ?" to each group member (party or raid)
-- exactly once. Only members that reply with a "Strategies: " line are treated
-- as bots (handled in the CHAT_MSG_WHISPER branch). Humans never respond, so
-- they are probed a single time and then ignored. Each probed member is flagged as a
-- joinCandidate so that, if this probe goes unanswered because the bot was still loading,
-- its later readiness whisper re-probes it (see the CHAT_MSG_WHISPER greeting branch).
-- Skipped during loginPhaseActive — bots may not be online yet on fresh
-- login; probing waits until detection resolves, then this sweep runs.
local function CB_ProbePartyForBots()
    if NS.loginPhaseActive then return end

    -- Forget probe records for members who have left, so a rejoin re-probes.
    local present = {}
    NS.CB_ForEachGroupMember(function(unit, nm)
        if nm then present[strlower(nm)] = true end
    end)
    for k in pairs(NS.probed) do
        if not present[k] then
            NS.probed[k] = nil; NS.awaitingProbe[k] = nil; NS.joinCandidates[k] = nil
        end
    end

    NS.CB_ForEachGroupMember(function(unit, nm)
        if nm and UnitIsPlayer(unit) then
            local key = strlower(nm)
            if not CleanBot_PartyBots[key] and not NS.probed[key] then
                NS.probed[key]         = true
                NS.awaitingProbe[key]  = true
                NS.joinCandidates[key] = nm   -- re-probe target if this probe goes unanswered
                NS.CB_SendBotCommand(nm, "co ?")
            end
        end
    end)
end

-- ============================================================
-- Self-bot management
-- ============================================================
-- mod-playerbots can register the player's own character as a bot. The authoritative
-- live signal is the server's "Enable/Disable player botAI" system message (parsed in
-- the CHAT_MSG_SYSTEM handler), which fires however the toggle happens — addon, login
-- auto-enable, or a manually typed `.playerbot bot self`. CB_SetSelfBotActive applies
-- that live state on the addon side; it never sends the toggle command itself (that is
-- a pure server toggle, sent only once on a fresh login — see PLAYER_ENTERING_WORLD).
--
-- NS.selfBotActive  = live state (driven by the messages; persisted only for reload).
-- NS.manageSelf     = auto-enable-on-login preference (Settings checkbox / first-time popup).

--- Applies the player's live self-bot state on the addon side (no command is sent).
--- active=true seeds the player as a known bot, reads real strategies, and surfaces them
--- in the lists; active=false drops them. Persists the state for /reload recovery.
---@param active boolean  Whether the player is currently a self-bot.
NS.CB_SetSelfBotActive = function(active)
    active = active and true or false
    NS.selfBotActive = active
    if CleanBot_SavedVars then CleanBot_SavedVars.selfBotActive = active end

    local name = UnitName("player")
    local key  = name and strlower(name)

    if active and key then
        -- Seed a known-bot entry (same shape as the ROSTER~ handler) so the player counts
        -- as a bot regardless of bridge state. Class comes from the client (always known).
        if not CleanBot_PartyBots[key] then
            local _, class = UnitClass("player")
            class = class or "WARRIOR"
            CleanBot_PartyBots[key] = {
                name      = name,
                class     = class,
                combat    = NS.CB_DefaultCombat(),
                nonCombat = NS.CB_DefaultNonCombat(),
                classData = NS.CB_DefaultClassData(class),
            }
        end

        -- Now that we're a live self-bot, resolve the bridge if it hasn't yet (the gate
        -- keys off NS.selfBotActive, so a self-whisper handshake can run solo).
        if NS.bridgeState == "unknown" and NS.CB_StartBridgeDetection then
            NS.CB_StartBridgeDetection()
        end

        -- Read the player's actual strategies. A bare "co ?" (awaitingCo, NOT coVerifyOnly)
        -- stores the combat reply then chains "nc ?" — a full read, same as the probe path.
        -- Always whispers (queries are never bridged), and self-whisper works here.
        local entry = CleanBot_PartyBots[key]
        if entry then
            entry.awaitingCo = true
            NS.CB_SendBotCommand(name, "co ?")
        end
    elseif key then
        CleanBot_PartyBots[key] = nil
    end

    if CleanBotFrame:IsShown() and NS.CleanBot_RefreshTabs then
        NS.CleanBot_RefreshTabs()
    end
end

-- ============================================================
-- Bridge allowlists — mirror of MultiBotBridge.cpp IsAllowed*()
-- Source: https://github.com/Wishmaster117/mod-multibot-bridge/blob/main/src/MultiBotBridge.cpp
-- Keep in sync with the server when the bridge is updated.
-- ============================================================

-- RUN~COMBAT — IsAllowedCombatCommand()
local BRIDGE_COMBAT_CMDS = {
    ["CO +FOCUS"]           = true,
    ["CO -FOCUS"]           = true,
    ["CO +DPS ASSIST"]      = true,
    ["CO -DPS ASSIST"]      = true,
    ["CO +AOE"]             = true,
    ["CO -AOE"]             = true,
    ["CO +DPS AOE"]         = true,
    ["CO -DPS AOE"]         = true,
    ["CO +TANK ASSIST"]     = true,
    ["CO -TANK ASSIST"]     = true,
    ["CO +AVOID AOE"]       = true,
    ["CO -AVOID AOE"]       = true,
    ["CO +SAVE MANA"]       = true,
    ["CO -SAVE MANA"]       = true,
    ["CO +THREAT"]          = true,
    ["CO -THREAT"]          = true,
    ["CO +BEHIND"]          = true,
    ["CO -BEHIND"]          = true,
    ["CO +WAIT FOR ATTACK"] = true,
    ["CO -WAIT FOR ATTACK"] = true,
    -- "wait for attack time N" (N = 0–60) handled via pattern below
}

-- RUN~LOOT — IsAllowedLootCommand()  (case-sensitive after trim)
local BRIDGE_LOOT_CMDS = {
    ["nc +loot"] = true,
    ["nc -loot"] = true,
    ["ll all"]   = true,
    ["ll normal"] = true,
    ["ll gray"]  = true,
    ["ll quest"] = true,
    ["ll skill"] = true,
}

-- RUN~RTI — IsAllowedRTIIcon()
local BRIDGE_RTI_ICONS = {
    ["STAR"]     = true,
    ["CIRCLE"]   = true,
    ["DIAMOND"]  = true,
    ["TRIANGLE"] = true,
    ["MOON"]     = true,
    ["SQUARE"]   = true,
    ["CROSS"]    = true,
    ["SKULL"]    = true,
}

---@param command string  The bot command being routed.
---@return string|nil      The bridge opcode ("COMBAT"/"POSITION"/"LOOT"/"RTI") or nil to whisper.
local function CB_GetBridgeOpcode(command)
    -- COMBAT: static set
    if BRIDGE_COMBAT_CMDS[strupper(command)] then return "COMBAT" end

    -- COMBAT: "wait for attack time N" — no "co" prefix, N must be 0–60
    local n = strmatch(command, "^[Ww][Aa][Ii][Tt]%s+[Ff][Oo][Rr]%s+[Aa][Tt][Tt][Aa][Cc][Kk]%s+[Tt][Ii][Mm][Ee]%s+(%d+)$")
    if n and tonumber(n) <= 60 then return "COMBAT" end

    -- POSITION: "disperse disable" or "disperse set N" (0 < N ≤ 100)
    local lower = strlower(command)
    if lower == "disperse disable" then return "POSITION" end
    local dval = strmatch(lower, "^disperse set%s+(.+)$")
    if dval then
        local v = tonumber(dval)
        if v and v > 0 and v <= 100 then return "POSITION" end
    end

    -- LOOT: static set (case-sensitive)
    if BRIDGE_LOOT_CMDS[command] then return "LOOT" end

    -- RTI: "attack/pull rti target", "rti <icon>", "rti cc <icon>"
    local upper = strupper(command)
    if upper == "ATTACK RTI TARGET" or upper == "PULL RTI TARGET" then return "RTI" end
    local rtiIcon = strmatch(upper, "^RTI%s+(%S+)$")
    if rtiIcon and BRIDGE_RTI_ICONS[rtiIcon] then return "RTI" end
    local rtiCCIcon = strmatch(upper, "^RTI%s+CC%s+(%S+)$")
    if rtiCCIcon and BRIDGE_RTI_ICONS[rtiCCIcon] then return "RTI" end

    return nil
end

-- Returns the effective bridge state, respecting NS.debugBridgeOverride.
-- Use this instead of reading NS.bridgeState directly inside CB_SendBotCommand
-- so that /cbdebug bridge on/off can exercise both code paths without a real bridge.
local function CB_EffectiveBridgeState()
    return NS.debugBridgeOverride or NS.bridgeState
end

-- Sends a bridge addon packet on the correct channel:
--   • In a raid  → "RAID"   ("PARTY" does not reach raid members)
--   • In a party → "PARTY"
--   • Solo, with or without self-management → "WHISPER" to self. The server bridge replies
--     directly to the sender (player->SendDirectMessage in MultiBotBridge.cpp) and its chat
--     hook fires on the whisper overload regardless of recipient, so a self-whisper completes
--     the handshake and carries all GET~/RUN~ traffic with no group present.
--   Solo used to require NS.selfBotActive here, which made the bridge unreachable until
--   something was already grouped — exactly wrong for the account-scoped endpoints (ALT_ROSTER,
--   BOT_CONNECT), whose whole job is bringing the FIRST alt online. Unverified in 3.3.5 with no
--   bot online at all: if the client drops a self-addressed addon whisper, detection simply times
--   out to "absent" and every caller keeps its SAY fallback.
local function CB_SendBridge(msg)
    if GetNumRaidMembers() > 0 then
        SendAddonMessage("MBOT", msg, "RAID")
    elseif GetNumPartyMembers() > 0 then
        SendAddonMessage("MBOT", msg, "PARTY")
    else
        SendAddonMessage("MBOT", msg, "WHISPER", UnitName("player"))
    end
end

-- Command-reply window: bots confirm nearly every command with a whisper — a one-line ack
-- ("Picking ...", "Wait for attack time set to ...") or a multi-line dump (items/quests/spec).
-- Rather than enumerate every reply string, we open a per-bot window the instant we whisper a
-- command; ChatFilter.lua suppresses that bot's whispers while the window is open and slides it
-- forward as each reply line arrives, so the window brackets the whole burst and closes after
-- WHISPER_SILENCE of quiet (the same silence basis the collection flags use). Keyed by
-- lowercased name so it also covers discovery probes to not-yet-cached members.
NS.botReplyWindow = NS.botReplyWindow or {}   -- [lowername] = GetTime() deadline

---@param botName string  The bot we just whispered a command/query to.
---@param extraLines number|nil  Reply lines the command prints BEYOND the first — `ll ?` answers
---   "Loot strategy: …" and then "Always loot items: …". Widening the window by one silence per
---   expected extra line keeps a slow bot's tail line inside the bracket instead of leaking it to
---   chat (a busy bot can answer more than WHISPER_SILENCE apart). Clamped to 4.
local function CB_MarkExpectReply(botName, extraLines)
    if botName and botName ~= "" then
        local extra = math.min(math.max(tonumber(extraLines) or 0, 0), 4)
        NS.botReplyWindow[strlower(botName)] = GetTime() + NS.WHISPER_SILENCE * (1 + extra)
    end
end
-- Exposed so broadcast (party/raid) commands can open reply windows for the bots
-- they reach, letting ChatFilter hide their whispered replies (CommandControls.lua).
NS.CB_MarkExpectReply = CB_MarkExpectReply

-- Outgoing whisper provenance: CHAT_MSG_WHISPER_INFORM can't tell an addon-sent command from
-- one the user typed by hand, so we tag each command whisper we send. ChatFilter.lua hides only
-- the tagged ones, leaving manually typed whispers to a bot visible. Keyed by recipient+text,
-- holding a short list of send timestamps (a list, not a flag, so two identical commands in a
-- row each get their own tag); ChatFilter consumes one per matching INFORM and expires stale
-- tags (a failed send fires no INFORM, so its tag must not linger and hide a later manual one).
NS.selfWhispers = NS.selfWhispers or {}   -- ["lowerRecipient\0text"] = { GetTime(), ... }

---@param recipient string  Whisper target (bot name).
---@param text      string  Exact whisper text the addon is sending.
local function CB_TagSelfWhisper(recipient, text)
    if not recipient or recipient == "" then return end
    local k    = strlower(recipient) .. "\0" .. (text or "")
    local list = NS.selfWhispers[k]
    if not list then list = {}; NS.selfWhispers[k] = list end
    list[#list + 1] = GetTime()
end

-- Same provenance problem for broadcast commands: the player's own party/raid echo
-- (CHAT_MSG_PARTY/RAID, sender = the player) is indistinguishable from a manually typed line, so we
-- tag each broadcast CleanBot sends. Keyed by text only (sender is always the player); ChatFilter
-- consumes one tag per matching echo and expires stale ones.
NS.selfGroupMessages = NS.selfGroupMessages or {}   -- [text] = { GetTime(), ... }

---@param text string  Exact party/raid message the addon is broadcasting.
local function CB_TagSelfGroup(text)
    if not text or text == "" then return end
    local list = NS.selfGroupMessages[text]
    if not list then list = {}; NS.selfGroupMessages[text] = list end
    list[#list + 1] = GetTime()
end
NS.CB_TagSelfGroup = CB_TagSelfGroup

-- Newer mod-multibot-bridge builds reject RUN~ requests with an empty request token
-- (BAD_TOKEN). Send a short unique token per request: [A-Za-z0-9-_.:] only.
local cbRunToken = 0
local function CB_NextRunToken()
    cbRunToken = (cbRunToken + 1) % 1000000
    return "cb" .. cbRunToken
end

-- Raw dispatch: the actual bridge-or-whisper send. Routes through the bridge (silent) when
-- present and the command is allowlisted; otherwise whispers. Honors the debugSimulate and
-- debugBridgeOverride toggles. Called by the serial queue (for whispers) and directly for
-- bridge/simulated commands — NOT to be called directly for ad-hoc whispers; use
-- CB_SendBotCommand so they serialize.
---@param botName string  Target bot's name (whisper recipient / bridge BOT field).
---@param command string  The command text to run.
---@param extraReplyLines number|nil  Expected reply lines beyond the first (see CB_MarkExpectReply).
local function CB_SendBotCommandRaw(botName, command, extraReplyLines)
    if NS.debugSimulate then
        NS.CB_Print("|cff888888[simulate]|r → " .. botName .. ": " .. command)
        return
    end
    if CB_EffectiveBridgeState() == "present" then
        local opcode = CB_GetBridgeOpcode(command)
        if opcode then
            CB_SendBridge("RUN~" .. opcode .. "~BOT~" .. botName .. "~" .. CB_NextRunToken() .. "~" .. command)
            return
        end
    end
    CB_MarkExpectReply(botName, extraReplyLines)
    CB_TagSelfWhisper(botName, command)
    SendChatMessage(command, "WHISPER", nil, botName)
end
NS.CB_SendBotCommandRaw = CB_SendBotCommandRaw  -- for queued fetch/move sends (avoids re-enqueue)

-- Sends a command to a bot. WHISPER commands are serialized through the bot's request queue
-- so their (possibly multi-line, link-bearing) replies never interleave with another reply
-- stream and corrupt our parsing. Bridge commands (structured addon messages, no whisper
-- reply) and simulated commands bypass the queue so they stay snappy.
---@param extraReplyLines number|nil  Expected reply lines beyond the first — widens the bot's
---   reply window so a multi-line answer is hidden in full (see CB_MarkExpectReply).
NS.CB_SendBotCommand = function(botName, command, extraReplyLines)
    -- Simulate prints, no reply; bridge is a fast addon message with no whisper stream.
    if NS.debugSimulate
        or (CB_EffectiveBridgeState() == "present" and CB_GetBridgeOpcode(command)) then
        CB_SendBotCommandRaw(botName, command, extraReplyLines)
        return
    end
    NS.CB_EnqueueRequest(strlower(botName),
        function() CB_SendBotCommandRaw(botName, command, extraReplyLines) end)
end

--- Applies a fetched combat/non-combat strategy snapshot to a bot's entry,
--- creating a minimal entry if none exists yet (e.g. state arrived before
--- ROSTER~/DETAIL~), and repaints its tab. Shared by the legacy flat STATE~
--- handler and the framed STATE_BEGIN/STATE_ITEM/STATE_END handlers below.
---@param name      string  Bot's display name (not lowercased).
---@param combatStr string  ", "-separated combat strategy list.
---@param ncStr     string  ", "-separated non-combat strategy list.
local function CB_ApplyStateSnapshot(name, combatStr, ncStr)
    name = name and name:match("^%s*(.-)%s*$")
    if not name or name == "" then return end
    local key   = strlower(name)
    local entry = CleanBot_PartyBots[key]
    if not entry then
        local class = NS.CB_ResolveClass(name, "WARRIOR")
        entry = {
            name      = name,
            class     = class,
            combat    = NS.CB_DefaultCombat(),
            nonCombat = NS.CB_DefaultNonCombat(),
            classData = NS.CB_DefaultClassData(class),
        }
        CleanBot_PartyBots[key] = entry
    else
        entry.class = NS.CB_ResolveClass(name, entry.class)
    end
    NS.CB_StoreCombat(entry, combatStr)
    NS.CB_StoreNonCombat(entry, ncStr)
    if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key) end
end

-- Per-bot staging buffer for the framed STATE_BEGIN/STATE_ITEM/STATE_END
-- protocol — accumulates strategies between STATE_BEGIN and STATE_END, since
-- they arrive as individual small packets rather than one joined string.
NS.stateFrameStaging = NS.stateFrameStaging or {}  -- [botNameLower] = { name, combat = {}, nonCombat = {} }

--- Sends a GET~STATES request. Always includes a token: with no token the
--- server uses its legacy per-bot single-packet sender, which silently drops
--- (never sends, only logs server-side) any bot whose combined strategy list
--- doesn't fit in one 255-byte addon message — with a token, it uses the
--- framed sender (STATES_BEGIN/STATE_BEGIN/STATE_ITEM/STATE_END/STATES_END),
--- which sends each strategy as its own small packet instead of one big one.
local function CB_SendGetStates()
    CB_SendBridge("GET~STATES~" .. tostring(math.random(100000, 999999)))
end

NS.CB_RequestSync = function()
    if NS.syncPending then return end
    NS.syncPending = true
    NS.CB_After(0.5, function()
        NS.syncPending = false
        if CB_EffectiveBridgeState() == "present" then
            CB_SendBridge("GET~ROSTER")
            CB_SendBridge("GET~DETAILS")
            CB_SendGetStates()
            -- Formations and loot configuration in two silent sweeps instead of a "formation ?"
            -- and an "ll ?" whisper per bot.
            NS.CB_RequestFormations()
            NS.CB_RequestLootStrategies()
        elseif CB_EffectiveBridgeState() == "absent" then
            CB_ProbePartyForBots()
        end
        if CleanBotFrame:IsShown() then
            NS.CleanBot_RefreshTabs()
        end
    end)
end

--- Convenience wrapper: kicks off a debounced roster/details/states sync.
NS.CB_RequestRosterThenRefresh = function()
    NS.CB_RequestSync()
end

-- Lightweight, debounced strategy-state re-sync (bridge path). Unlike
-- CB_RequestSync it sends ONLY GET~STATES — no ROSTER/DETAILS and no RefreshTabs —
-- so it reconciles strategy flags (via the framed STATE_* handlers → CB_StoreCombat/
-- CB_StoreNonCombat → CB_UpdateTabData) without tab/inspect churn. Used to verify a
-- strategy toggle silently after sending it over the bridge.
NS.statesPending = false
NS.CB_RequestStates = function()
    if NS.statesPending then return end
    NS.statesPending = true
    NS.CB_After(0.4, function()
        NS.statesPending = false
        if CB_EffectiveBridgeState() == "present" then
            CB_SendGetStates()
        end
    end)
end

-- ============================================================
-- Movement formation over the bridge (GET~FORMATIONS)
-- ============================================================
-- "GET~FORMATIONS~GROUP~~<token>" is answered with one silent burst listing every group bot's
-- current formation (see SendFormationPackets in
-- modules/mod-multibot-bridge/src/MultiBotBridge.cpp):
--   FORMATIONS_BEGIN~token~botCount
--   FORMATIONS_ITEM~token~encodedName~encodedFormation     (one per bot)
--   FORMATIONS_END~token~sentCount
-- This replaces the per-bot "formation ?" whisper: that query cost one visible "Formation: …"
-- whisper per bot per refresh, which is exactly the chatter the "hide bot chatter" setting was
-- papering over (its reply window is a 0.5 s heuristic, so a late or extra reply line escaped).
-- The endpoint predates the capability list and is therefore not advertised in CAPS, so it is not
-- capability-gated here. An older bridge rejects it with ERR~GET~FORMATIONS~~UNKNOWN_GET — note the
-- EMPTY token, which is why BridgeRpc also matches an ERR to an in-flight request by request type;
-- without that the read would only fall back once its timeout expired.
NS.formationsPending = false   -- true while a sweep is in flight (dedup)
NS.formationsLastAt  = 0       -- GetTime() of the last sent sweep (rate floor)
NS.FORMATIONS_MIN_INTERVAL = 2 -- seconds between sweeps, so per-bot fetches can't fan out

--- Returns the roster entry for a bot, creating a minimal one when a bridge row arrives before
--- ROSTER~/DETAIL~ did (mirrors CB_ApplyStateSnapshot). Shared by the formation and loot reads.
---@param name string  Bot display name (already URL-decoded).
---@return table|nil   Entry (nil for an unusable name)
---@return string|nil  Its CleanBot_PartyBots key
local function CB_EnsureBotEntry(name)
    name = name and name:match("^%s*(.-)%s*$")
    if not name or name == "" then return nil end

    local key   = strlower(name)
    local entry = CleanBot_PartyBots[key]
    if entry then return entry, key end

    local class = NS.CB_ResolveClass(name, "WARRIOR")
    entry = {
        name      = name,
        class     = class,
        combat    = NS.CB_DefaultCombat(),
        nonCombat = NS.CB_DefaultNonCombat(),
        classData = NS.CB_DefaultClassData(class),
    }
    CleanBot_PartyBots[key] = entry
    return entry, key
end

--- Applies one FORMATIONS_ITEM row to a bot entry and repaints its tab. "?" means the server has
--- no formation for that bot, so an existing cached value is kept.
---@param name string       Bot display name (already URL-decoded).
---@param formation string  Formation token as the bot saved it ("chaos", "arrow", …).
local function CB_ApplyFormation(name, formation)
    if not formation or formation == "" or formation == "?" then return end

    local entry, key = CB_EnsureBotEntry(name)
    if not entry then return end
    if entry.formation == formation then return end

    entry.formation = formation
    if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key, { formation = true }) end
end

--- Whisper fallback: ask every known bot that still has no cached formation. Runs only when the
--- bridge is absent or the FORMATIONS read failed, so no-bridge users keep the feature.
local function CB_FetchFormationsByWhisper()
    for _, entry in pairs(CleanBot_PartyBots) do
        if entry and entry.name and not entry.formation then
            NS.CB_SendBotCommand(entry.name, "formation ?")
        end
    end
end

--- Reads every group bot's formation in one silent bridge round-trip, replacing the per-bot
--- "formation ?" whispers. Debounced by an in-flight flag plus a minimum interval, and coalesced
--- inside CB_Request, so the many per-bot fetches a tab refresh triggers cost a single packet.
---@param force boolean|nil  Ignore the minimum-interval floor (used after a state reset).
---@return boolean           True when the bridge took the read over (sent, in flight, or just
---                           sent) — the caller must then NOT whisper "formation ?" itself.
NS.CB_RequestFormations = function(force)
    if CB_EffectiveBridgeState() ~= "present" or not NS.CB_Request then return false end
    if NS.formationsPending then return true end
    if not force and (GetTime() - NS.formationsLastAt) < NS.FORMATIONS_MIN_INTERVAL then
        -- A sweep just went out; its reply already covers this bot. Let the caller whisper so a
        -- bot that joined after that sweep still gets an answer instead of waiting for a sync.
        return false
    end

    NS.formationsPending = true
    NS.formationsLastAt  = GetTime()
    NS.CB_Request({
        type     = "FORMATIONS",
        args     = { "GROUP", "", "<token>" },   -- scope GROUP, no target, token echoed
        tags     = {
            FORMATIONS_ITEM = function(fields)
                CB_ApplyFormation(fields[3] and CB_UrlDecode(fields[3]) or "",
                    fields[4] and CB_UrlDecode(fields[4]) or "")
            end,
        },
        done     = "FORMATIONS_END",
        coalesce = true,
        timeout  = 6,
        onDone   = function() NS.formationsPending = false end,
        fallback = function() CB_FetchFormationsByWhisper() end,
    })
    return true
end

-- ============================================================
-- Loot configuration over the bridge (GET~LOOTS)
-- ============================================================
-- "GET~LOOTS~GROUP~~<token>" answers in one silent burst what "ll ?" answers per bot in two visible
-- whisper lines (capability LOOT_READ_V1, see SendLootStrategyPackets in
-- modules/mod-multibot-bridge/src/MultiBotBridge.cpp):
--   LOOTS_BEGIN~token~botCount
--   LOOTS_ITEM~token~encodedName~encodedStrategy~alwaysLootCount   (one per bot)
--   LOOTS_LOOTLIST~token~encodedName~id[,id…]                      (0..n per bot, packed to wire size)
--   LOOTS_END~token~sentCount~truncated(0|1)
-- Unlike FORMATIONS this endpoint IS capability-gated: a bridge without it never sees the request,
-- and every caller keeps its "ll ?" whisper. The strategy arrives on the ITEM row, before any id
-- list, so a truncated reply still yields every bot's strategy; partial id lists are simply
-- dropped (nothing but a future UI reads them) and the next sweep retries.
NS.lootPending = false     -- true while a sweep is in flight (dedup)
NS.lootLastAt  = 0         -- GetTime() of the last sent sweep (rate floor)
NS.LOOT_MIN_INTERVAL = 2   -- seconds between sweeps, mirroring FORMATIONS_MIN_INTERVAL

-- Bots whose always-loot ids are still arriving: key -> { got, want, ids }.
local lootRows = {}

--- LOOTS_ITEM: the strategy is authoritative straight away; the count declares how many of the
--- bot's always-loot item ids to expect in the LOOTLIST packets that follow it.
local function CB_HandleLootItem(fields)
    local name     = fields[3] and CB_UrlDecode(fields[3]) or ""
    local strategy = fields[4] and CB_UrlDecode(fields[4]) or ""

    local entry, key = CB_EnsureBotEntry(name)
    if not entry then return end

    if strategy ~= "" and strategy ~= "?" then
        strategy = strlower(strategy)          -- same normalisation as the whispered reply parser
        if entry.lootStrategy ~= strategy then
            entry.lootStrategy = strategy
            if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key, { loot = true }) end
        end
    end

    -- The count is how many ids THIS reply carries (the server truncates very long lists), so a zero
    -- is an answer, not a missing one: the bot pins nothing. Publishing that as an empty table is
    -- what lets the UI say "nothing extra" instead of "not read" — nil stays reserved for no answer.
    local want = tonumber(fields[5]) or 0
    lootRows[key] = want > 0 and { got = 0, want = want, ids = {} } or nil
    if want == 0 then
        local had = entry.alwaysLootItems
        if not had or #had > 0 then
            entry.alwaysLootItems = {}
            if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key, { loot = true }) end
        end
    end
end

--- LOOTS_LOOTLIST: appends the packed ids it carries to its bot's row and stores the list once the
--- count announced by the ITEM row is complete. An unknown bot, a row already stored, or more ids
--- than announced all end with the surplus ignored rather than a half-list being published.
local function CB_HandleLootList(fields)
    local name = fields[3] and CB_UrlDecode(fields[3]) or ""
    local key  = strlower(name)
    local row  = lootRows[key]
    if not row then return end

    for i = 4, #fields do
        for idText in tostring(fields[i] or ""):gmatch("[^,]+") do
            local id = tonumber(idText)
            if id and row.got < row.want then
                row.ids[#row.ids + 1] = id
                row.got = row.got + 1
            end
        end
    end

    if row.got >= row.want then
        -- Only publish a complete list, and only repaint when it actually changed — a sweep that
        -- re-reads an unchanged bot must not churn the panels.
        local entry = CleanBot_PartyBots[key]
        if entry and table.concat(entry.alwaysLootItems or {}, ",") ~= table.concat(row.ids, ",") then
            entry.alwaysLootItems = row.ids
            if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key, { loot = true }) end
        end
        lootRows[key] = nil
    end
end

--- Whisper fallback: ask every known bot that still has no cached loot strategy. Runs when the
--- bridge is absent or too old for LOOT_READ_V1, so those users keep today's behaviour. `1` extra
--- reply line brackets both lines of the answer (see CB_MarkExpectReply).
local function CB_FetchLootStrategiesByWhisper()
    for _, entry in pairs(CleanBot_PartyBots) do
        if entry and entry.name and not entry.lootStrategy then
            NS.CB_SendBotCommand(entry.name, "ll ?", 1)
        end
    end
end

--- Reads every group bot's loot strategy (and always-loot list) in one silent bridge round-trip,
--- replacing the per-bot "ll ?" whispers. Same debounce/coalesce shape as CB_RequestFormations.
---@param force boolean|nil  Ignore the minimum-interval floor (used after a state reset).
---@return boolean           True when the bridge owns this read — the caller must then NOT whisper
---                           "ll ?" itself. False also means "no bridge / no LOOT_READ_V1 cap".
NS.CB_RequestLootStrategies = function(force)
    if CB_EffectiveBridgeState() ~= "present" or not NS.CB_Request then return false end
    if not NS.CB_HasCap("LOOT_READ") then return false end
    if NS.lootPending then return true end
    if not force and (GetTime() - NS.lootLastAt) < NS.LOOT_MIN_INTERVAL then
        -- A sweep just went out; let the caller whisper so a bot that joined after it is not left
        -- waiting for the next sync (same reasoning as the formation sweep).
        return false
    end

    NS.lootPending = true
    NS.lootLastAt  = GetTime()
    lootRows       = {}
    NS.CB_Request({
        type     = "LOOTS",
        cap      = "LOOT_READ",
        args     = { "GROUP", "", "<token>" },   -- scope GROUP, no target, token echoed
        tags     = {
            LOOTS_ITEM     = CB_HandleLootItem,
            LOOTS_LOOTLIST = CB_HandleLootList,
        },
        done     = "LOOTS_END",
        coalesce = true,
        timeout  = 6,
        onDone   = function() NS.lootPending = false end,
        fallback = function() CB_FetchLootStrategiesByWhisper() end,
    })
    return true
end

-- ============================================================
-- Loot strategy WRITE over the bridge (RUN~LOOT_STRATEGY)
-- ============================================================
-- Replaces one "ll <strategy>" whisper per bot — and the "Loot strategy set to ..." ack each one
-- prints, which ChatFilter has to swallow. One scoped request changes the whole group and answers
-- LOOT_STRATEGY_RESULT~scope~target~token~strategy~canonical~OK|ERR~reason~matched~changed.
-- Server side: RunLootStrategyCommand in modules/mod-multibot-bridge/src/MultiBotBridge.cpp.
-- Capability-gated on LOOT_STRATEGY_V1, so an older bridge never sees the request and every caller
-- keeps its whispers — which is why this returns a synchronous yes/no instead of degrading inside a
-- callback: the caller must know NOW whether to whisper, and a fallback here could only ever double
-- the whisper path rather than replace it.
-- Canonical names only, mirroring the server's closed vocabulary: the dropdown offers exactly these
-- four, and sending anything else buys a round trip and a BAD_STRATEGY.
-- "quest" (Quest + Gathering, a patched-Playerbots mode) is deliberately absent: no published bridge
-- build knows it, so it would be rejected. It falls through to the "ll quest" whisper, where
-- Playerbots itself resolves the name and acks "Loot strategy set to <mode>" (parsed below).
local LOOT_STRATEGY_NAMES = { normal = true, gray = true, disenchant = true, all = true }

--- Applies one LOOT_STRATEGY_RESULT to the cache so the panel shows what the server confirmed.
--- The reply is the authority: canonicalStrategy is what the bot is now on, so an alias or a
--- default can never be hidden by an optimistic local write. Declared before the requester because
--- Lua resolves a `local function` at its declaration point, not at call time.
---@param fields string[]  Wire fields of the result frame ([1] is the tag).
---@param names string[]|nil  The bots this request was for; nil means the whole group.
local function CB_ReconcileLootStrategy(fields, names)
    local verdict   = fields[7] or "ERR"
    local canonical = fields[6] and CB_UrlDecode(fields[6]) or ""
    if verdict ~= "OK" or canonical == "" then return end   -- the cache already says the truth

    local changed = {}
    local function mark(name)
        local entry, key = CB_EnsureBotEntry(name)
        if entry then
            entry.lootStrategy = canonical
            changed[key or name] = entry
        end
    end

    if names and #names > 0 then
        for _, name in ipairs(names) do mark(name) end
    else
        for _, entry in pairs(CleanBot_PartyBots) do
            if entry and entry.name then mark(entry.name) end
        end
    end

    if NS.CB_UpdateTabData and next(changed) then
        for key in pairs(changed) do NS.CB_UpdateTabData(key, { loot = true }) end
    end
end
NS.CB_ReconcileLootStrategy = CB_ReconcileLootStrategy

--- Sends one strategy request for a single scope. Kept separate so a basket of bots can loop it.
--- CB_Request answers (handle, verdict) - the verdict is the SECOND return, so binding the first to
--- a local and comparing it to "sent" can only ever be false, which would leave this feature
--- silently whispering forever.
---@param names string[]|nil  One name for BOT scope, nil/empty for the whole group.
---@param strategy string     Canonical name.
---@return string|nil         CB_Request verdict, or nil when it refused to touch the wire.
local function CB_LootStrategySent(verdict)
    return verdict == "sent" or verdict == "queued" or verdict == "coalesced"
end

local function CB_SendLootStrategyRequest(names, strategy)
    -- Group scope only when it really means the group; a named bot gets BOT scope.
    local scope, target = "GROUP", ""
    if names and #names > 0 then
        scope, target = "BOT", names[1]
    end

    local _, verdict = NS.CB_Request({
        type         = "LOOT_STRATEGY",
        verb         = "RUN",
        cap          = "LOOT_STRATEGY",
        args         = { scope, target or "", "<token>", strategy },
        done         = "LOOT_STRATEGY_RESULT",
        tags         = {
            LOOT_STRATEGY_RESULT = function(fields)
                CB_ReconcileLootStrategy(fields, names)
            end,
        },
        maxPerWindow = 8,      -- mirrors kLootStrategyRateLimit / kLootStrategyRateWindow
        window       = 2,
        timeout      = 6,
    })
    return verdict
end

--- Requests a loot strategy change over the bridge when the bridge can serve it.
---@param names string[]|nil  Bot names to change; nil or empty means every bot in the group.
---@param strategy string     Canonical name: normal | gray | disenchant | all.
---@return boolean            True when the bridge owns the write — the caller must NOT whisper.
--                            False means no bridge, no cap, a bad name or a refused verdict: the
--                            caller whispers exactly as it did before this endpoint existed.
NS.CB_TrySetLootStrategy = function(names, strategy)
    if not NS.CB_Request or CB_EffectiveBridgeState() ~= "present" then return false end
    if not NS.CB_HasCap("LOOT_STRATEGY") then return false end
    if type(strategy) ~= "string" or not LOOT_STRATEGY_NAMES[strategy] then return false end

    if names and #names > 1 then
        -- A basket of specific bots goes out one BOT-scoped request each: GROUP scope would also
        -- change bots the player did not select. The rate mirror queues them against the server's
        -- 8-per-2 s window instead of overflowing it.
        local sent = false
        for _, name in ipairs(names) do
            if CB_LootStrategySent(CB_SendLootStrategyRequest({ name }, strategy)) then sent = true end
        end
        return sent
    end

    local verdict = CB_SendLootStrategyRequest(names, strategy)
    -- A nil verdict means CB_Request refused to touch the wire (no bridge / no cap / rate verdict);
    -- the caller whispers and behaviour is today's behaviour.
    return CB_LootStrategySent(verdict)
end

-- ============================================================
-- Always-loot read model (what the UI shows)
--
-- LOOT_READ_V1 put each bot's pinned-item list into entry.alwaysLootItems, but nothing displayed it.
-- Three states have to stay distinct or the panel lies: nil = never answered (no bridge, or one too
-- old), an empty table = answered and the bot pins nothing, a list = the bot pins those ids. Group
-- slots bind several bots at once, so the summary also has to say when the members disagree.
-- ============================================================

-- Tooltip length caps: a group slot binds up to 24 bots and a bot can pin dozens of items.
NS.LOOT_TIP_MAX_BOTS = 10
NS.LOOT_TIP_MAX_ITEMS = 15

--- Summarises the cached always-loot lists for a set of bots. Lists are compared as SETS: the server
--- sends ids ascending (a std::set) but the addon keeps whatever order arrives, so a sorted copy is
--- the signature rather than trusting the wire order. `ids` is therefore returned sorted.
---@param keys string[]  Bot name-keys (CleanBot_PartyBots indices).
---@return table  { total, read, state, ids } — state is "unknown" (nothing answered), "none" (all
---  answers empty), "same" (all answers identical and non-empty), "mixed" (answers differ) or
---  "partial" (some bots answered, others have not). `ids` is the shared list for "none"/"same".
NS.CB_AlwaysLootSummary = function(keys)
    local total, read, sig, state = 0, 0, nil, nil
    for _, key in ipairs(keys or {}) do
        total = total + 1
        local entry = CleanBot_PartyBots[key]
        local list  = entry and entry.alwaysLootItems
        if type(list) == "table" then
            read = read + 1
            local sorted = {}
            for _, id in ipairs(list) do sorted[#sorted + 1] = id end
            table.sort(sorted)
            local joined = table.concat(sorted, ",")
            if not sig then sig = joined end
            if sig ~= joined then state = "mixed" end
        end
    end

    if not state then
        if read == 0 then state = "unknown"
        elseif read < total then state = "partial"
        elseif sig == "" then state = "none"
        else state = "same" end
    end

    local ids
    if state == "none" or state == "same" then
        ids = {}
        for idText in (sig or ""):gmatch("[^,]+") do ids[#ids + 1] = tonumber(idText) end
    end
    return { total = total, read = read, state = state, ids = ids }
end

--- Names one item id from the client's own cache. These are items the bot has pinned, which the
--- player's client may never have seen, so an unknown id falls back to its number rather than
--- disappearing from the list.
---@param id number  Item entry id.
---@return string    Item name, or "#<id>" when the client has no tooltip for it.
local function CB_ItemName(id)
    local name = (type(GetItemInfo) == "function" and GetItemInfo(id)) or nil
    return name or ("#" .. tostring(id))
end

--- Tooltip lines listing how much each bound bot pins. A group slot can bind two dozen bots, so the
--- list is capped and the remainder counted rather than running off the screen.
---@param keys string[]  Bot name-keys to describe.
---@return string[]       Two lines per bot: its name, then its count or "not read yet".
local function CB_BotLootLines(keys)
    keys = keys or {}
    local lines, shown = {}, 0
    for _, key in ipairs(keys) do
        if shown >= NS.LOOT_TIP_MAX_BOTS then break end
        shown = shown + 1
        local entry = CleanBot_PartyBots[key]
        local list  = entry and entry.alwaysLootItems
        lines[#lines + 1] = (entry and entry.name) or key
        lines[#lines + 1] = type(list) == "table"
            and string.format("  %d item(s)", #list) or "  not read yet"
    end
    if #keys > shown then lines[#lines + 1] = string.format("  ... and %d more", #keys - shown) end
    return lines
end

--- Turns a summary into what the panel prints and what its tooltip explains. Kept apart from the
--- rendering so the wording — including the "not read yet" case that must not read as "nothing" —
--- is testable without a UI.
---@param keys string[]  Bot name-keys the row describes.
---@return string  Collapsed row text (never empty).
---@return string  Tooltip body: the item names, or why there are none to show.
NS.CB_AlwaysLootView = function(keys)
    local sum   = NS.CB_AlwaysLootSummary(keys)
    local text  = nil
    local lines = {}

    if sum.state == "unknown" then
        text = "Not read"
        lines[#lines + 1] =
            "The server has not reported these bots' pinned-item lists."
        lines[#lines + 1] =
            "Needs a MultiBot Bridge that reports loot settings; until then this stays unknown rather than empty."
    elseif sum.state == "partial" then
        text = string.format("%d of %d read", sum.read, sum.total)
        for _, line in ipairs(CB_BotLootLines(keys)) do lines[#lines + 1] = line end
    elseif sum.state == "mixed" then
        text = string.format("Varies (%d of %d read)", sum.read, sum.total)
        for _, line in ipairs(CB_BotLootLines(keys)) do lines[#lines + 1] = line end
    elseif sum.state == "none" then
        text = "Nothing extra"
        lines[#lines + 1] = "No items are pinned: these bots loot only what their loot quality allows."
    else
        local ids, n = sum.ids or {}, #(sum.ids or {})
        text = n == 1 and "1 item" or string.format("%d items", n)
        for i = 1, math.min(n, NS.LOOT_TIP_MAX_ITEMS) do lines[#lines + 1] = CB_ItemName(ids[i]) end
        if n > NS.LOOT_TIP_MAX_ITEMS then
            lines[#lines + 1] = string.format("... and %d more", n - NS.LOOT_TIP_MAX_ITEMS)
        end
    end

    -- The write half is still the bot's own command, so say where to change it (see "Left from the
    -- chatter list": there is no bridge verb for this yet).
    lines[#lines + 1] = " "; lines[#lines + 1] = "Pinned by name or link with the bot's ll command."
    return text, table.concat(lines, "\n")
end

-- Authoritative per-bot re-read of strategies + formation + loot — used to VERIFY/reconcile after a
-- command that optimistically rewrites a bot's whole state (e.g. the Individual tab's "reset botAI",
-- applied optimistically by Overhear). Unlike CB_RequestSync this targets one ALREADY-KNOWN bot —
-- CB_RequestSync's no-bridge probe (CB_ProbePartyForBots) skips known bots, so it can't re-read here.
-- "co ?" needs awaitingCo set so its reply is parsed and chains "nc ?" (mirrors CB_SetSelfBotActive);
-- it queues BEHIND the triggering command, so it reads post-command state. Formation and loot use
-- the silent bridge reads where those exist, which cannot ride that queue — they are scheduled after
-- it instead, buying the same ordering. Each reply repaints via CB_UpdateTabData, overwriting the
-- optimistic guess with the bot's real values.
---@param key     string  Bot name-key (CleanBot_PartyBots index).
---@param botName string  The bot's name (whisper recipient).
NS.CB_RereadBotState = function(key, botName)
    local entry = key and CleanBot_PartyBots[key]
    if not (entry and botName) then return end
    entry.awaitingCo = true
    NS.CB_SendBotCommand(botName, "co ?")
    -- Formation and loot: the silent bulk reads replace both whispers. Delay them past the queued
    -- reset so they read post-command state — the ordering guarantee the whispered queries had for
    -- free. Without a bridge (or, for loot, without LOOT_READ_V1) each falls back to its whisper.
    if CB_EffectiveBridgeState() == "present" then
        NS.CB_After(1.5, function()
            NS.CB_RequestFormations(true)
            if not NS.CB_RequestLootStrategies(true) then
                NS.CB_SendBotCommand(botName, "ll ?", 1)   -- two answer lines: bracket both
            end
        end)
    else
        NS.CB_SendBotCommand(botName, "formation ?")
        NS.CB_SendBotCommand(botName, "ll ?", 1)
    end
end

-- ============================================================
-- Inventory item sell via bridge (ITEM_SELL_SINGLE_V1)
-- ============================================================
-- Sends a structured INVENTORY_ITEM_SELL packet to the bridge for selling an item.
-- The bridge validates bot state, rate limits, and position accuracy, then returns
-- a structured response with exact status (OK/ERR + reason).
--
-- Packet format: "INVENTORY_ITEM_SELL~botName~token~bag~slot~itemId~count"
-- Response:      "INVENTORY_ITEM_SELL~botName~token~OK/ERR~reason~bag~slot~itemId~soldCount"
--
-- Rate limiting: CleanBot enforces a per-bot cooldown (SELL_COOLDOWN_MS) to avoid
-- hitting the server-side rate limit. Tracks last sell time per bot key.
NS.SELL_COOLDOWN_MS = 250  -- minimum ms between sells per bot (server rate limit headroom)

-- Last sell timestamp per bot key (for rate limiting).
NS.sellCooldowns = NS.sellCooldowns or {}  -- [key] = GetTime() * 1000

--- Checks whether we can sell for this bot (rate limit check).
---@param key string  Bot name-key.
---@return boolean canSell, number waitMs  Whether to proceed; ms to wait if throttled.
local function CB_CanSell(key)
    local now = GetTime() * 1000
    local last = NS.sellCooldowns[key] or 0
    local elapsed = now - last
    if elapsed < NS.SELL_COOLDOWN_MS then
        return false, NS.SELL_COOLDOWN_MS - elapsed
    end
    return true, 0
end

--- Sends a structured sell packet via the bridge for ITEM_SELL_SINGLE_V1.
---@param key     string  Bot name-key (CleanBot_PartyBots index).
---@param botName string  Bot's display name.
---@param bag     number  Bag index (0-4).
---@param slot    number  Slot within bag (1-36).
---@param itemId  number  Item template ID.
---@param count   number  Number of items to sell.
NS.CB_SendInventoryItemSell = function(key, botName, bag, slot, itemId, count)
    if CB_EffectiveBridgeState() ~= "present" then
        -- Fallback: use whisper command (original behavior)
        return false
    end

    local canSell, waitMs = CB_CanSell(key)
    if not canSell then
        -- Throttled by CleanBot's rate limiter — queue for later
        NS.CB_After(waitMs / 1000, function()
            NS.CB_SendInventoryItemSell(key, botName, bag, slot, itemId, count)
        end)
        return true  -- queued
    end

    NS.sellCooldowns[key] = GetTime() * 1000

    local token = tostring(math.random(100000, 999999))
    CB_SendBridge("RUN~ITEM_SELL~" .. botName .. "~" .. token .. "~" .. bag .. "~" .. slot .. "~" .. itemId .. "~" .. count)
    return true
end

-- ============================================================
-- Whole-bag item actions (SELL_GREY, etc.) via ITEM_ACTION
-- ============================================================
-- Unlike ITEM_SELL (single item, needs exact bag/slot), ITEM_ACTION's SELL_GREY
-- scans the bot's entire inventory server-side and sells everything gray in one
-- round trip — no client-side bag/slot bookkeeping needed. This is the right
-- primitive for a bulk "Sell Trash" button.
--
-- Request:  "RUN~ITEM_ACTION~botName~token~action~itemId~count"
--           (itemId/count are literally "0"/"0" for SELL_GREY/SELL_VENDOR/OPEN_ITEMS)
-- Response: "INVENTORY_ITEM_ACTION~botName~token~action~itemId~OK/ERR~reason~moved"
--
-- Server-side rate limit: 24 requests / 2s, shared across all bots for this player.
NS.itemActionCallbacks = NS.itemActionCallbacks or {}  -- [key] = { token, callback }

--- Runs a whole-inventory item action for one bot.
---@param key      string  Bot name-key.
---@param botName  string  Bot's display name.
---@param action   string  "SELL_GREY", "SELL_VENDOR", or "OPEN_ITEMS".
---@param callback fun(success:boolean, reason:string, moved:number)?  Called once the
---                        response arrives, or immediately with success=false if no
---                        bridge is present (caller should fall back to whisper).
---@return boolean sent  True if a bridge request was sent (false = no bridge).
NS.CB_RunItemAction = function(key, botName, action, callback)
    if CB_EffectiveBridgeState() ~= "present" then
        if callback then callback(false, "NO_BRIDGE", 0) end
        return false
    end

    local token = tostring(math.random(100000, 999999))
    NS.itemActionCallbacks[key] = { token = token, callback = callback }
    CB_SendBridge("RUN~ITEM_ACTION~" .. botName .. "~" .. token .. "~" .. action .. "~0~0")
    return true
end

-- ============================================================
-- Exact (bag/slot-accurate) inventory lookup — INVENTORY_EXACT
-- ============================================================
-- The regular GET~INVENTORY snapshot merges stacks by itemId and carries no
-- bag/slot, so it can't drive a single-item ITEM_SELL packet (which needs the
-- real bag/slot/count of one physical stack). This query resolves that,
-- on-demand, right before a single-item sell/move.
--
-- Server-side rate limit: 8 requests / 2s, shared across all bots for this
-- player — fine for on-demand single-item lookups, but never poll this.
--
-- Request:  "GET~INVENTORY_EXACT~botName~token"
-- Response: INV_EXACT_BEGIN~name~token
--           INV_ITEM_LOC~name~token~bag~slot~itemId~count~soulbound   (0+ times)
--           INV_EXACT_END~name~token
--        or INV_EXACT_ERROR~name~token~reason   (e.g. FORBIDDEN, RATE_LIMIT)
NS.exactInventoryAwait = NS.exactInventoryAwait or {}  -- [key] = { token, items, callback }

--- Requests a bot's exact per-stack inventory (bag/slot/itemId/count per stack).
---@param key      string  Bot name-key.
---@param botName  string  Bot's display name.
---@param callback fun(items:table?, err:string?)  items = array of
---                        {bag, slot, itemId, count, soulbound}; nil + err on failure.
---@return boolean sent  False if no bridge is present (callback still fires with NO_BRIDGE).
NS.CB_RequestInventoryExact = function(key, botName, callback)
    if CB_EffectiveBridgeState() ~= "present" then
        callback(nil, "NO_BRIDGE")
        return false
    end
    local token = tostring(math.random(100000, 999999))
    NS.exactInventoryAwait[key] = { token = token, items = {}, callback = callback }
    CB_SendBridge("GET~INVENTORY_EXACT~" .. botName .. "~" .. token)
    return true
end

-- Rate-limit cleanup: expire stale cooldowns every 60 seconds to prevent memory growth.
local function CB_CleanupSellCooldowns()
    local now = GetTime() * 1000
    for key, last in pairs(NS.sellCooldowns) do
        if now - last > 60000 then
            NS.sellCooldowns[key] = nil
        end
    end
end
NS.CB_CleanupSellCooldowns = CB_CleanupSellCooldowns


-- Periodic cleanup: schedule self-recurring cleanup every 60 seconds.
-- Uses a simple OnUpdate-based timer that re-schedules itself.
local sellCleanupFrame = CreateFrame("Frame")
sellCleanupFrame.elapsed = 0
sellCleanupFrame:Hide()  -- hidden but fires OnUpdate
sellCleanupFrame:SetScript("OnUpdate", function(self, elapsed)
    self.elapsed = self.elapsed + elapsed
    if self.elapsed > 60 then
        CB_CleanupSellCooldowns()
        self.elapsed = 0  -- reset counter
    end
end)
-- Start the cleanup timer after a short delay (so other frames are ready)
NS.CB_After(5, function() sellCleanupFrame:Show() end)


-- Sends a combat/non-combat strategy toggle, then arranges an authoritative
-- re-read so the optimistic UI converges to the bot's real state (self-healing).
-- Path-aware to avoid reintroducing bridge whisper spam:
--   bridge present → send the toggle as usual (allowlisted singles stay silent),
--                    then a silent debounced GET~STATES (CB_RequestStates).
--   no bridge      → send the atomic combined form "<prefix> <toggle>,?" so the
--                    bot's "Strategies:" reply (still via CHAT_MSG_WHISPER) reflects
--                    the post-set state; arm awaitingCo/awaitingNc to consume it.
-- expectMap = { [field] = bool } of the toggled strategies; recorded for the
-- /cbdebug verify mismatch check (only when NS.debugVerify is on).
---@param slot      table   The bound slot (resolves the live bot via slot.key/.name).
---@param prefix    string  "co" or "nc".
---@param toggleStr string  Toggle body, e.g. "+focus", "-aoe", "+arms,-fury,-prot".
---@param expectMap table?  field→expected-bool map for the debug mismatch check.
NS.CB_SendStrategyToggle = function(slot, prefix, toggleStr, expectMap)
    local entry = CleanBot_PartyBots[slot.key]

    if entry and NS.debugVerify and expectMap then
        local section = (prefix == "co") and "combat" or "nonCombat"
        entry.stratExpect = entry.stratExpect or {}
        local acc = entry.stratExpect[section] or {}
        for f, v in pairs(expectMap) do acc[f] = v end   -- merge so rapid toggles all check
        entry.stratExpect[section] = acc
    end

    if CB_EffectiveBridgeState() == "present" then
        NS.CB_SendBotCommand(slot.name, prefix .. " " .. toggleStr)
        NS.CB_RequestStates()
    else
        NS.CB_SendBotCommand(slot.name, prefix .. " " .. toggleStr .. ",?")
        if entry then
            if prefix == "co" then
                entry.awaitingCo   = true
                entry.coVerifyOnly = true   -- parse the combat reply but don't chain "nc ?"
            else
                entry.awaitingNc = true
            end
        end
    end
end

-- Finalizes a whisper-path quest collection: swaps the staged quests into the
-- live list and re-renders if the bot's quest frame is open. Shared by the
-- summary-line terminator and the silence-timeout fallback below.
---@param key   string  Bot name-key.
---@param entry table   The bot roster entry being finalized.
local function CB_FinalizeQuestCollection(key, entry)
    entry.awaitingQuests = false
    entry.questTimeout   = 0
    -- Only swap when the reply actually arrived: a lost/late reply times out with
    -- empty staging, and overwriting would wipe a good list (mirrors invReplyArrived).
    if entry.questReplyArrived and entry.questStaging then
        entry.quests = entry.questStaging
    end
    entry.questStaging = nil
    local f = NS.botQuestFrames and NS.botQuestFrames[key]
    if f and f:IsShown() and NS.CB_RenderQuests then NS.CB_RenderQuests(key) end
end

-- ============================================================
-- Premade talent-spec list cache  (per class, in-memory)
-- "talents spec list" replies one line per premade: "1. arms pve (51-0-20)"
-- where the name is the exact "talents spec <name>" argument (== dropdown cmd)
-- and (t1-t2-t3) is the per-tree point spread. CB_SyncTalentSpec matches the
-- inspected bot's tree totals against these spreads to identify its premade.
-- ============================================================
NS.premadeSpecs         = {}   -- [class] = { { name = "arms pve", t = {51,0,20} }, ... }
NS.premadeSpecsFetching = {}   -- [class] = true while a list fetch is in flight

-- Whispers "talents spec list" to one bot of the class and arms collection.
-- One fetch per class per session; the reply lines are collected in the
-- CHAT_MSG_WHISPER handler and finalized on 2s silence in invTickFrame.
---@param key   string  Bot name-key of the bot to query.
---@param entry table   The bot roster entry (provides name/class).
NS.CB_FetchSpecList = function(key, entry)
    if not entry or not entry.class then return end
    if NS.premadeSpecs[entry.class] or NS.premadeSpecsFetching[entry.class] then return end
    NS.premadeSpecsFetching[entry.class] = true
    -- Enqueue: the silence timer (specListTimeout) must start at SEND time, not now, or a
    -- deferred send behind other requests would finalize before the reply arrives.
    NS.CB_EnqueueRequest(key, function()
        entry.awaitingSpecList = true
        entry.specListTimeout  = 0
        entry.specListStaging  = {}
        NS.CB_SendBotCommandRaw(entry.name, "talents spec list")
    end)
end

-- Publishes a collected spec list to the per-class cache and re-runs the
-- pending talent sync that requested it.
---@param key   string  Bot name-key.
---@param entry table   The bot roster entry being finalized.
local function CB_FinalizeSpecList(key, entry)
    entry.awaitingSpecList = false
    entry.specListTimeout  = 0
    if entry.class then
        NS.premadeSpecsFetching[entry.class] = nil
        -- Publish even an empty list so a server with no premades doesn't refetch
        -- on every inspect; the sync just falls back to tree-name display.
        NS.premadeSpecs[entry.class] = entry.specListStaging or {}
    end
    entry.specListStaging = nil
    if NS.CB_SyncTalentSpec then NS.CB_SyncTalentSpec(key) end
end

-- How long a whisper collection waits in SILENCE before declaring itself done.
-- The clock resets on every line received, so this must cover (a) the bot's
-- time-to-first-reply after our query and (b) the max gap between burst lines —
-- NOT the total reply length. Bots reply fast on a healthy server; favor snappy
-- UX when things run smoothly over graceful degradation under lag.
-- Tune with /cbtiming (measures both first-reply latency and inter-line gaps).
-- 0.5 chosen from /cbtiming measurements on a healthy server (2026-06).
NS.WHISPER_SILENCE = 0.5

-- ── Per-bot serial whisper queue ─────────────────────────────────────────
-- A bot's reply (items / bank / stats list, a "Strategies:" line, a "put X to bank"
-- confirmation, …) is a whisper that can span many lines and may echo item links. Sending
-- another whisper before it finishes interleaves the replies and corrupts our parsing
-- (duplicate items, items snapping back). So EVERY whisper to a bot is queued and sent ONE
-- AT A TIME. The queue owns a single generic busy flag (wqBusy): set when a request is sent,
-- and cleared once the bot's reply has gone silent (each incoming whisper resets the timer in
-- CHAT_MSG_WHISPER). Typed flags like awaitingInventory still drive parsing/finalize/lock, but
-- the queue's advancement is governed solely by wqBusy, so it works uniformly for every kind
-- of request. Bridge/simulated commands don't whisper and bypass the queue (see CB_SendBotCommand).

---@param key string  Bot name-key.
local function CB_PumpQueue(key)
    local entry = CleanBot_PartyBots[key]
    if not entry or not entry.reqQueue or entry.wqBusy then return end
    local send = table.remove(entry.reqQueue, 1)
    if send then
        entry.wqBusy    = true   -- held until the reply goes silent (tick below)
        entry.wqTimeout = 0
        send()
    end
end

-- Enqueues a whisper request (`send` performs the actual raw whisper). Runs immediately when
-- the bot is idle, else after the in-flight request's reply completes.
---@param key  string  Bot name-key.
---@param send fun()   Performs the raw whisper send.
NS.CB_EnqueueRequest = function(key, send)
    local entry = CleanBot_PartyBots[key]
    if not entry then
        -- No per-bot entry to serialize against — e.g. a no-bridge discovery probe
        -- ("co ?") to a member not yet known to be a bot. There is no reply stream to
        -- interleave with, so send immediately rather than dropping it.
        send()
        return
    end
    entry.reqQueue = entry.reqQueue or {}
    entry.reqQueue[#entry.reqQueue + 1] = send
    CB_PumpQueue(key)
end

-- Tick inventory, money, quest, and spec-list timeouts for the whisper path
-- (silence = collection done), then drain the serial request queue as bots go idle.
local invTickFrame = CreateFrame("Frame")
invTickFrame:SetScript("OnUpdate", function(self, dt)
    for key, entry in pairs(CleanBot_PartyBots) do
        if entry.awaitingSpecList then
            entry.specListTimeout = (entry.specListTimeout or 0) + dt
            if entry.specListTimeout >= NS.WHISPER_SILENCE then
                CB_FinalizeSpecList(key, entry)
            end
        end

        if entry.awaitingQuests then
            entry.questTimeout = (entry.questTimeout or 0) + dt
            if entry.questTimeout >= NS.WHISPER_SILENCE then
                CB_FinalizeQuestCollection(key, entry)
            end
        end

        if entry.awaitingInventory then
            entry.invTimeout = (entry.invTimeout or 0) + dt
            if entry.invTimeout >= NS.WHISPER_SILENCE then
                entry.awaitingInventory = false
                entry.invTimeout        = 0

                -- Whisper path only (marked by invStaging): atomically swap the
                -- freshly-staged items in (replacing the preserved stale set) so
                -- a refresh updates cleanly, then fetch money/bag separately so
                -- its reply arrives on its own and isn't swallowed here.
                -- On the bridge path invStaging is nil and INV_END has normally
                -- already rendered; this branch is just a safety-net flag clear.
                -- Only swap when the reply actually arrived: a lost/late reply times
                -- out with empty staging, and overwriting would wipe a good list.
                if entry.invStaging then
                    if entry.invReplyArrived and entry.inventory then
                        entry.inventory.items = entry.invStaging
                        -- Inventory just changed (e.g. Sell Trash) — force past the TTL so the
                        -- bag/money totals reflect the new state (in-flight dedup still applies).
                        NS.CB_FetchStats(entry, true)
                    end
                    entry.invStaging      = nil
                    entry.invReplyArrived = nil
                    entry.curItemSection  = nil
                end

                local f = NS.botInventoryFrames and NS.botInventoryFrames[key]
                if f and f:IsShown() then
                    NS.CB_RenderInventory(key)
                elseif f and NS.CB_SetInventoryLoading then
                    NS.CB_SetInventoryLoading(f, false)
                end
            end
        end

        if entry.awaitingBank then
            entry.bankTimeout = (entry.bankTimeout or 0) + dt
            if entry.bankTimeout >= NS.WHISPER_SILENCE then
                entry.awaitingBank = false
                entry.bankTimeout  = 0

                -- Whisper-only (bankStaging marker): swap the freshly-staged bank items
                -- in atomically, replacing the preserved stale set so a refresh updates
                -- cleanly. No money/bag fetch — the bank reply carries no summary.
                -- Only swap when the reply actually arrived (else keep the stale list,
                -- so a lost/late reply doesn't wipe the bank to empty).
                if entry.bankStaging then
                    if entry.bankReplyArrived and entry.bank then
                        entry.bank.items = entry.bankStaging
                    end
                    entry.bankStaging      = nil
                    entry.bankReplyArrived = nil
                end
                entry.curItemSection = nil

                local f = NS.botBankFrames and NS.botBankFrames[key]
                if f and f:IsShown() then
                    NS.CB_RenderBank(key)
                elseif f and NS.CB_SetInventoryLoading then
                    NS.CB_SetInventoryLoading(f, false)
                end
            end
        end

        if entry.awaitingMoney then
            entry.moneyTimeout = (entry.moneyTimeout or 0) + dt
            if entry.moneyTimeout >= NS.WHISPER_SILENCE then
                entry.awaitingMoney  = false
                entry.moneyTimeout   = 0
            end
        end

        -- Deposit/withdraw ("bank <link>") completion: arms the no-banker popup for the op
        -- window; cleared after silence (timer reset on each whisper from this bot, below).
        if entry.awaitingBankOp then
            entry.bankOpTimeout = (entry.bankOpTimeout or 0) + dt
            if entry.bankOpTimeout >= NS.WHISPER_SILENCE then
                entry.awaitingBankOp = false
                entry.bankOpTimeout  = 0
            end
        end

        -- Serial-queue completion: the in-flight request is done once the bot's reply stream
        -- goes silent. Runs AFTER the typed finalizes above (which parse/render this reply),
        -- so the next request is sent only once the current one is fully handled.
        if entry.wqBusy then
            entry.wqTimeout = (entry.wqTimeout or 0) + dt
            if entry.wqTimeout >= NS.WHISPER_SILENCE then
                entry.wqBusy = false
            end
        end

        -- Drain the serial whisper queue as the bot returns to idle.
        if entry.reqQueue and #entry.reqQueue > 0 and not entry.wqBusy then
            CB_PumpQueue(key)
        end
    end
end)

-- Performs the actual inventory fetch (sets the busy flag + sends). Runs from the serial
-- queue so it never overlaps another reply stream. Bridge path is instant; whisper path
-- streams the "items" reply, collected via invStaging and finalized on silence.
---@param key     string  Bot name-key (lowercased lookup key).
---@param botName string  Bot's display name (whisper/bridge target).
local function CB_DoFetchInventory(key, botName)
    local entry = CleanBot_PartyBots[key]
    if not entry then return end

    -- Preserve existing inventory while the fresh fetch is in flight so the
    -- frame can display stale-but-correct data instead of going blank.
    entry.inventory = entry.inventory or { items = {} }

    local useBridge = CB_EffectiveBridgeState() == "present"

    -- In-flight flag drives the loading overlay AND the interaction lock; cleared in
    -- CB_RenderInventory when data lands (or by the silence-timeout tick as a safety net).
    entry.awaitingInventory = true
    entry.invTimeout        = 0
    entry.curItemSection    = nil    -- reset header-routed staging for the new collection
    entry.invReplyArrived   = false  -- set true when the reply (header/item) actually lands

    -- Overlay policy: always for a first (empty) load, but for a refresh of an
    -- already-rendered grid only on the whisper path — bridge refreshes are
    -- near-instant, so a "Refreshing..." flash there is distracting noise.
    local invF = NS.botInventoryFrames and NS.botInventoryFrames[key]
    entry.invOverlay = (not (invF and invF.rendered)) or not useBridge
    if invF and invF:IsShown() and entry.invOverlay and NS.CB_SetInventoryLoading then
        NS.CB_SetInventoryLoading(invF, true)
    end

    if useBridge then
        CB_SendBridge("GET~INVENTORY~" .. botName .. "~inv")
    else
        -- invStaging is the whisper-path marker: its presence tells the tick to run the
        -- whisper finalize (swap + stats fetch). Fresh replies are collected here and only
        -- swapped into entry.inventory.items atomically once collection completes.
        -- Raw send: this already runs from the queue (CB_FetchInventory enqueued it).
        entry.invStaging = {}
        CB_SendBotCommandRaw(botName, "items")
    end
end

-- Enqueues an inventory fetch onto the bot's serial whisper queue (see CB_EnqueueRequest).
---@param key     string  Bot name-key (lowercased lookup key).
---@param botName string  Bot's display name (whisper/bridge target).
NS.CB_FetchInventory = function(key, botName)
    NS.CB_EnqueueRequest(key, function() CB_DoFetchInventory(key, botName) end)
end

-- How long a fetched "stats" reply is considered fresh. Re-selecting a bot within this
-- window reuses the cached money/XP/durability instead of re-whispering; older revisits
-- refetch so the values stay reasonably current.
NS.STATS_TTL = 30  -- seconds

-- Fetches a bot's "stats" reply (money, bag totals, durability, XP). The reply is
-- parsed in the awaitingMoney branch of CHAT_MSG_WHISPER (below). "stats" is a query,
-- so it always whispers (never allowlisted) and the reply returns via CHAT_MSG_WHISPER
-- regardless of CB_EffectiveBridgeState() — no override gating needed. This is the
-- single source of truth for the "stats" whisper: the inventory-finalize tick and the
-- on-demand XP-bar fetch both route through here.
--
-- Two guards keep this from spamming a bot (mirrors CB_FetchSpecList's guard pattern):
--   • in-flight dedup — never stack a second "stats" while one is awaiting a reply, so the
--     post-login RefreshTabs→SelectBot burst can't hammer the first bot once per frame.
--   • TTL freshness — skip the refetch when the cached reply is younger than STATS_TTL,
--     so re-selecting a recently-viewed bot reuses the cache. Pass force=true to bypass
--     the TTL (e.g. after an inventory change that may have altered bag/money); the
--     in-flight dedup still applies.
---@param entry table   The CleanBot_PartyBots entry to refresh.
---@param force boolean? Bypass the TTL freshness check (still respects in-flight dedup).
NS.CB_FetchStats = function(entry, force)
    if not entry or not entry.name then return end
    if entry.awaitingMoney then return end
    if not force and entry.statsAt and (GetTime() - entry.statsAt) < NS.STATS_TTL then
        return
    end
    -- Enqueue so the "stats" reply doesn't overlap an items/bank stream.
    NS.CB_EnqueueRequest(strlower(entry.name), function()
        entry.awaitingMoney = true
        entry.moneyTimeout  = 0
        CB_MarkExpectReply(entry.name)
        CB_TagSelfWhisper(entry.name, "stats")
        SendChatMessage("stats", "WHISPER", nil, entry.name)
    end)
end

-- Queries a bot's current movement formation. With the bridge present this is a no-op whisper:
-- one silent GET~FORMATIONS sweep covers every bot at once (see NS.CB_RequestFormations), and its
-- FORMATIONS_ITEM rows land in CB_ApplyFormation. Without a bridge it whispers "formation ?" and
-- the reply is parsed in the CHAT_MSG_WHISPER handler into entry.formation.
-- Cached: skips when entry.formation is already known unless `force` is set.
---@param entry table   The CleanBot_PartyBots entry to query.
---@param force boolean? Re-query even when a formation is already cached.
NS.CB_FetchFormation = function(entry, force)
    if not entry or not entry.name then return end
    if entry.formation and not force then return end
    if NS.CB_RequestFormations(force) then return end
    NS.CB_SendBotCommand(entry.name, "formation ?")
end

-- Queries a bot's current loot-quality strategy. With a bridge that advertises LOOT_READ_V1 this is
-- a no-op whisper: one silent GET~LOOTS sweep covers every bot (see NS.CB_RequestLootStrategies).
-- Otherwise it whispers "ll ?" and the reply ("Loot strategy: <mode>") is parsed in the
-- CHAT_MSG_WHISPER handler into entry.lootStrategy; `1` extra reply line widens the reply window to
-- cover both lines of that answer ("Loot strategy: …" then "Always loot items: …"), and
-- ChatFilter.lua hides the tail line by signature if it still slips out.
-- Cached: skips when entry.lootStrategy is already known unless `force` is set.
---@param entry table   The CleanBot_PartyBots entry to query.
---@param force boolean? Re-query even when a loot strategy is already cached.
NS.CB_FetchLootStrategy = function(entry, force)
    if not entry or not entry.name then return end
    if entry.lootStrategy and not force then return end
    if NS.CB_RequestLootStrategies(force) then return end
    NS.CB_SendBotCommand(entry.name, "ll ?", 1)
end

-- Fetches a bot's bank contents. Whisper-only — bank has no bridge packet, and the
-- reply (header "=== Bank ===" then item lines) is collected via the header-routed
-- staging branch in CHAT_MSG_WHISPER and finalized by the silence tick. The reply
-- carries no money/slot summary, so there is no stats fetch. Needs a banker NPC near
-- the bot; otherwise the bot replies "Cannot find banker nearby" (handled as a popup).
-- Performs the actual bank fetch (sets the busy flag + sends "bank"). Runs from the serial
-- queue so the multi-line reply never overlaps another stream.
---@param key     string  Bot name-key (lowercased lookup key).
---@param botName string  Bot's display name (whisper target).
local function CB_DoFetchBank(key, botName)
    local entry = CleanBot_PartyBots[key]
    if not entry then return end

    -- Preserve existing bank items while the fresh fetch is in flight (stale display).
    entry.bank            = entry.bank or { items = {} }
    entry.awaitingBank    = true
    entry.bankTimeout     = 0
    entry.curItemSection  = nil
    entry.bankReplyArrived = false  -- set true when the reply (header/item) actually lands

    -- Bank is always whisper-only (replies trickle in over ~0.5s+), so always show
    -- the overlay — "Loading..." on a first fetch, "Refreshing..." over rendered data.
    entry.bankOverlay = true
    local bf = NS.botBankFrames and NS.botBankFrames[key]
    if bf and bf:IsShown() and NS.CB_SetInventoryLoading then
        NS.CB_SetInventoryLoading(bf, true)
    end

    -- bankStaging is the whisper-path marker the silence tick keys off to finalize.
    -- Raw send: this already runs from the queue (CB_FetchBank enqueued it).
    entry.bankStaging = {}
    CB_SendBotCommandRaw(botName, "bank")
end

-- Enqueues a bank fetch onto the bot's serial whisper queue (see CB_EnqueueRequest).
---@param key     string  Bot name-key (lowercased lookup key).
---@param botName string  Bot's display name (whisper target).
NS.CB_FetchBank = function(key, botName)
    NS.CB_EnqueueRequest(key, function() CB_DoFetchBank(key, botName) end)
end

-- Debounced post-action reconcile. A burst of optimistic item moves (deposit/withdraw,
-- use, sell) bumps a per-entry token; the actual refetch fires once the user stops (token
-- still current) and only for the currently-open frames. The eager optimistic display
-- carries the UI in the meantime, and the refetch is enqueued so it is serialized behind
-- the move commands (no interleaving). Coalescing avoids one slow round-trip per move.
NS.RECONCILE_DELAY = 1.0
---@param key     string  Bot name-key.
---@param botName string  Bot's display name (fetch target).
NS.CB_ScheduleReconcile = function(key, botName)
    local entry = CleanBot_PartyBots[key]
    if not entry then return end
    entry.reconcileGen = (entry.reconcileGen or 0) + 1
    local gen = entry.reconcileGen
    NS.CB_After(NS.RECONCILE_DELAY, function()
        local e = CleanBot_PartyBots[key]
        if not e or e.reconcileGen ~= gen then return end  -- superseded by a newer action
        local invF  = NS.botInventoryFrames and NS.botInventoryFrames[key]
        local bankF = NS.botBankFrames and NS.botBankFrames[key]
        -- Enqueued (not sent inline): the queue runs these after the move commands' replies
        -- complete, so the list query reflects the finished moves and never interleaves.
        if invF  and invF:IsShown()  then NS.CB_FetchInventory(key, botName) end
        if bankF and bankF:IsShown() then NS.CB_FetchBank(key, botName) end
    end)
end

-- Overheard inventory/bank/equip command (Overhear.lua) → re-sync any open window for that bot.
-- Reuses the coalesced reconcile (inventory + bank, each gated on its window being shown). For the
-- currently-viewed bot also refresh the equipment inspect, mirroring the UNIT_INVENTORY_CHANGED path.
NS.CB_On(NS.EV.BOT_INVENTORY_DIRTY, function(key)
    local entry = CleanBot_PartyBots[key]
    if not entry then return end
    NS.CB_ScheduleReconcile(key, entry.name)
    if key == NS.selectedBotKey and NS.tabList and NS.CB_QueueEquipRefresh then
        for _, info in ipairs(NS.tabList) do
            if info.key == key and info.unit then
                NS.CB_QueueEquipRefresh({ { key = key, unit = info.unit } })
                break
            end
        end
    end
end)

---@param key     string        Bot name-key (lowercased lookup key).
---@param botName string        Bot's display name (whisper/bridge target).
---@param anchor  table|string? Placement forwarded to CB_ToggleInventory ("CENTER", a frame, or nil).
NS.CB_RequestInventory = function(key, botName, anchor)
    NS.CB_FetchInventory(key, botName)
    NS.CB_ToggleInventory(key, botName, anchor)
end

-- Fetches the quest log for a bot. Bridge path sends a structured GET~QUESTS
-- request; the QUESTS_BEGIN/ITEM/END packets are handled below in the
-- CHAT_MSG_ADDON block. Whisper fallback sends "quests" and parses the reply
-- lines in the CHAT_MSG_WHISPER handler into the same { {id, status, name} } shape.
-- The live entry.quests is intentionally NOT cleared here: the bridge path
-- resets it on QUESTS_BEGIN, and the whisper path swaps fresh data in on
-- finalize (CB_FinalizeQuestCollection) — so the last render survives on screen
-- until the new list is ready.
---@param key     string  Bot name-key (lowercased lookup key).
---@param botName string  Bot's display name (whisper/bridge target).
NS.CB_FetchQuests = function(key, botName)
    local entry = CleanBot_PartyBots[key]
    if not entry then return end

    if CB_EffectiveBridgeState() == "present" then
        CB_SendBridge("GET~QUESTS~ALL~" .. botName .. "~quests")
    else
        -- Whisper path: enqueue so the multi-line "quests all" reply is serialized; the typed
        -- flags are set at SEND time (the queued function) so the silence timer starts then.
        -- Lines are collected into staging keyed by section header (Incompleted/Completed) and
        -- swapped in on the summary line or after silence (invTickFrame).
        NS.CB_EnqueueRequest(key, function()
            entry.awaitingQuests    = true
            entry.questTimeout      = 0
            entry.questStatus       = "I"   -- current section; flipped by reply headers
            entry.questStaging      = {}
            entry.questReplyArrived = false
            -- "quests all" (not bare "quests", which only prints the summary) makes the
            -- bot stream the per-quest lines + section headers we parse — mirrors the
            -- bridge's GET~QUESTS~ALL mode.
            NS.CB_SendBotCommandRaw(botName, "quests all")
        end)
    end
end

-- ============================================================
-- Bridge handshake
-- ============================================================
local function CB_BridgeRequest()
    NS.CB_RequestSync()
end

local function CB_SendHello()
    -- CB_SendBridge picks the channel: group broadcast, or a self-whisper when solo. Always
    -- worth asking — an account-scoped endpoint may answer even with no bots in existence.
    CB_SendBridge("HELLO~1")
end

-- Sends HELLO and, if no HELLO_ACK arrives within the timeout, declares the
-- bridge absent and switches to no-bridge (whisper) discovery. Only runs while
-- the bridge state is still unknown.
local function CB_StartBridgeDetection()
    if NS.bridgeState ~= "unknown" then return end
    if NS.bridgeDetecting then return end           -- a detection timer is already running
    -- No group/self-bot precondition: solo detection runs over a self-whisper (CB_SendBridge),
    -- and bailing out here used to leave NS.loginPhaseActive set for the rest of the session.
    NS.bridgeDetecting = true
    CB_SendHello()

    NS.CB_After(3, function()
        NS.bridgeDetecting  = false
        NS.loginPhaseActive = false   -- login gate lifted regardless of outcome
        if NS.bridgeState == "unknown" then
            NS.bridgeState = "absent"
            -- Keep the Debug tab's "Auto (<state>)" label current.
            if NS.CB_RefreshDebugTab then NS.CB_RefreshDebugTab() end

            -- Detection done with no bridge: run the probe sweep now that login gating is
            -- lifted. It probes every current member (flagging each as a joinCandidate), so a
            -- bot ready during detection is caught here; a not-yet-ready one is caught later by
            -- its readiness whisper.
            NS.CB_RequestSync()
        end
    end)
end

-- Exposed so the self-bot toggle can kick off detection the moment it's enabled
-- (the function is idempotent — guards on state / in-progress / nothing-to-detect).
NS.CB_StartBridgeDetection = CB_StartBridgeDetection

-- ============================================================
-- Bridge: listen for MBOT messages and party changes
-- ============================================================
local bridgeFrame = CreateFrame("Frame")
bridgeFrame:RegisterEvent("CHAT_MSG_ADDON")
bridgeFrame:RegisterEvent("CHAT_MSG_WHISPER")
bridgeFrame:RegisterEvent("CHAT_MSG_SYSTEM")
bridgeFrame:RegisterEvent("PARTY_MEMBERS_CHANGED")
bridgeFrame:RegisterEvent("RAID_ROSTER_UPDATE")
bridgeFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
bridgeFrame:RegisterEvent("UNIT_INVENTORY_CHANGED")
bridgeFrame:RegisterEvent("INSPECT_TALENT_READY")
bridgeFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
bridgeFrame:RegisterEvent("PLAYER_LOGOUT")
bridgeFrame:SetScript("OnEvent", function(self, event, ...)
    if event == "CHAT_MSG_WHISPER" then
        local msg, sender = ...
        local key   = strlower(sender)
        local entry = CleanBot_PartyBots[key]

        -- Readiness detection (no-bridge): a bot announces itself once loaded by whispering the
        -- player. The greeting text varies across playerbots versions ("Hi", "Hi!", "Hello", …),
        -- so we trigger on the whisper itself, not its content. Group membership is checked LIVE
        -- here (not via a pre-set flag) so a greeting that arrives before our roster-change
        -- handler runs still triggers immediately, independent of event ordering.
        -- We probe on the FIRST unsolicited whisper from a current group member (not yet probed),
        -- OR re-probe a joinCandidate whose earlier sweep probe went unanswered while it loaded.
        -- Clearing the candidate bounds a chatty human to a single stray probe. Excludes a
        -- "Strategies:" line (the reply, handled below), known bots, and the fresh-login window.
        if not entry and not NS.loginPhaseActive
           and strsub(msg, 1, 12) ~= "Strategies: "
           and CB_EffectiveBridgeState() ~= "present"
           and (not NS.probed[key] or NS.joinCandidates[key]) then
            local inGroup = false
            NS.CB_ForEachGroupMember(function(unit, nm) if nm == sender then inGroup = true end end)
            if inGroup then
                NS.probed[key]         = true
                NS.awaitingProbe[key]  = true
                NS.joinCandidates[key] = nil
                NS.CB_SendBotCommand(sender, "co ?")
                return
            end
        end

        -- Keep the serial queue's silence timer (and a deposit/withdraw's op timer) alive while
        -- this bot's reply streams in, so the queue waits for the full reply before advancing.
        if entry and entry.wqBusy then entry.wqTimeout = 0 end
        if entry and entry.awaitingBankOp then entry.bankOpTimeout = 0 end

        -- No-banker error: a bank list/deposit/withdraw issued with no banker NPC near
        -- the bot. The chat filter hides this line from chat, but this handler still
        -- receives it (filters are display-only). Surface it as an explanatory popup.
        if entry and (entry.awaitingBank or entry.awaitingBankOp)
           and strfind(msg, "Cannot find banker nearby", 1, true) then
            entry.awaitingBank   = false
            entry.bankStaging    = nil
            entry.bankTimeout    = 0
            entry.awaitingBankOp = false
            entry.bankOpTimeout  = 0
            entry.curItemSection = nil
            local bf = NS.botBankFrames and NS.botBankFrames[key]
            if bf and NS.CB_SetInventoryLoading then NS.CB_SetInventoryLoading(bf, false) end
            StaticPopup_Show("CLEANBOT_NO_BANKER", entry.name)
            return
        end

        -- Guild-bank deposit failure ("guild bank <item>" from the inventory menu). The reply is
        -- hidden from chat by the reply-window filter, so surface the reason as a popup. Gated on
        -- entry (a managed bot), so a human whisper can't trip it. Success ("put to guild bank")
        -- falls through — hidden by the filter and ignored by parsing.
        if entry and (strfind(msg, "Cannot find the guild bank nearby", 1, true)
            or strfind(msg, "to guild bank. I have no rights", 1, true)
            or strfind(msg, "I'm not in your guild!", 1, true)) then
            StaticPopup_Show("CLEANBOT_NO_GUILD_BANK", entry.name)
            return
        end

        -- Spec-list collection: reply lines from "talents spec list", one premade
        -- per line, e.g. "1. arms pve (51-0-20)". Only actual spec lines are consumed
        -- (and reset the silence timeout); any other line falls through to the branches
        -- below. This matters because a "stats" fetch on the same select interleaves its
        -- reply ("… 92/150% XP") with the spec stream — if we returned on every line we
        -- would swallow that stats reply and the XP bar would never populate.
        -- Finalized by the silence tick in invTickFrame (CB_FinalizeSpecList).
        if entry and entry.awaitingSpecList then
            local name, t1, t2, t3 = msg:match("^%s*%d+%.%s+(.-)%s+%((%d+)%-(%d+)%-(%d+)%)%s*$")
            if name then
                entry.specListTimeout = 0
                if entry.specListStaging then
                    entry.specListStaging[#entry.specListStaging + 1] = {
                        name = name,
                        t    = { tonumber(t1), tonumber(t2), tonumber(t3) },
                    }
                end
                return
            end
        end

        -- Item collection (whisper path): inventory ("items") and bank ("bank") replies
        -- share the same item-line format, so they're separated by their section headers
        -- ("=== Inventory ===" / "=== Bank ==="). curItemSection tracks which collection
        -- the following |Hitem: lines belong to, so a concurrent inventory + bank fetch
        -- can't cross-contaminate. Gated on the *Staging markers (whisper-only) rather
        -- than the awaiting flags, so a bridge-path inventory fetch — which sets
        -- awaitingInventory but never sends "items" — doesn't swallow unrelated whispers.
        if entry and (entry.invStaging or entry.bankStaging) then
            -- A header (or any item line) means the reply actually arrived — recorded so
            -- the finalize can tell "bot reported empty" from "reply lost/late" and never
            -- wipe a good list on a timeout with empty staging.
            if strfind(msg, "=== Bank ===", 1, true) then
                entry.curItemSection = "bank";      entry.bankReplyArrived = true; entry.bankTimeout = 0; return
            elseif strfind(msg, "=== Inventory ===", 1, true) then
                entry.curItemSection = "inventory"; entry.invReplyArrived  = true; entry.invTimeout  = 0; return
            end

            if strfind(msg, "|Hitem:", 1, true) then
                local item = NS.CB_ParseItemLine and NS.CB_ParseItemLine(msg)
                if item then
                    if entry.curItemSection == "bank" and entry.bankStaging then
                        entry.bankStaging[#entry.bankStaging + 1] = item
                        entry.bankReplyArrived = true
                    elseif entry.invStaging then   -- inventory (default before any header)
                        entry.invStaging[#entry.invStaging + 1] = item
                        entry.invReplyArrived = true
                    end
                end
            end
            -- Reset whichever collection's silence timer this line belongs to.
            if entry.curItemSection == "bank" then entry.bankTimeout = 0
            else entry.invTimeout = 0 end
            return
        end

        -- Money/stats capture (whisper path): reply from "stats" whisper.
        -- The real reply is laced with WoW color/hyperlink escape codes, e.g.
        --   "2g 34s 56c, |h|cff20ff2012/16|h|cffffffff Bag, |cff...87% (5g 24s)|cffffffff Dur, |cff...45/67%|cffffffff XP"
        -- so we strip the |c / |h / |r escapes first, then parse the cleaned text.
        -- The bag count is FREE/TOTAL (not used/total); convert to used to match
        -- the bridge's INV_SUMMARY semantics (which reports used/total).
        -- Each money denomination is optional (e.g. a broke bot omits gold).
        -- Identify the stats reply by its CONTENT SIGNATURE — it always carries the
        -- "Bag" and "Dur" fields — rather than trusting the awaitingMoney flag alone.
        -- This is essential because other replies (e.g. talent spec-list lines) can
        -- interleave with the stats reply while awaitingMoney is still set; keying off
        -- the flag would mis-parse such a line and clear awaitingMoney prematurely.
        -- Signature matching also rescues a reply that arrives after the 0.5s
        -- WHISPER_SILENCE window has already cleared awaitingMoney (cold bot / slow
        -- round-trip) — otherwise the XP bar would never populate until a warm refetch.
        if entry and strfind(msg, "Bag", 1, true) and strfind(msg, "Dur", 1, true) then
            local clean = msg:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|h", ""):gsub("|r", "")
            local xpCur, xpMax = clean:match("(%d+)/(%d+)%%%s*XP")
            if clean:match("%d+/%d+%s*Bag") then
                entry.moneyTimeout  = 0
                entry.awaitingMoney = false
                entry.statsAt       = GetTime()   -- mark fresh for the CB_FetchStats TTL

                -- Coins live before the Bag field; the repair cost inside "(…) Dur" is
                -- money-formatted too, so a missing denomination must not match it.
                local moneyPart = clean:match("^(.-)%d+/%d+%s*Bag") or ""
                local gold   = tonumber(moneyPart:match("(%d+)g")) or 0
                local silver = tonumber(moneyPart:match("(%d+)s")) or 0
                local copper = tonumber(moneyPart:match("(%d+)c")) or 0
                entry.money  = { gold = gold, silver = silver, copper = copper }

                -- Bag totals are not available from the "items" whisper, but stats gives them.
                local bagFree, bagTotal = clean:match("(%d+)/(%d+)%s*Bag")
                if bagFree and entry.inventory then
                    bagFree  = tonumber(bagFree)
                    bagTotal = tonumber(bagTotal)
                    entry.inventory.bagTotal = bagTotal
                    entry.inventory.bagUsed  = bagTotal - bagFree
                end

                -- Durability and XP are whisper-only — store for future display.
                -- Dur is "N% (repair cost) Dur"; XP is "cur/rest% XP".
                local durPct     = tonumber(clean:match("(%d+)%%%s*%(.-%)%s*Dur"))
                entry.durability = durPct
                entry.xpPercent  = xpCur and (tonumber(xpCur) .. "/" .. tonumber(xpMax)) or nil

                local f = NS.botInventoryFrames and NS.botInventoryFrames[strlower(sender)]
                if f and f:IsShown() then NS.CB_RenderInventory(strlower(sender)) end

                -- Fresh money/durability/XP just landed — repaint the bot's tab entry
                -- (the roster list's gold display isn't tied to the inventory window,
                -- so it needs its own explicit refresh here or it looks stale until a
                -- manual refresh re-fetches everything).
                if NS.CB_UpdateTabData then NS.CB_UpdateTabData(strlower(sender)) end

                -- XP just landed — repaint the paperdoll XP bar if this bot is live.
                if NS.CB_RefreshXPBarForKey then NS.CB_RefreshXPBarForKey(strlower(sender)) end
                return
            end
        end

        -- Quest list collection (whisper path): reply to the "quests" command.
        -- The bot streams section headers (Incompleted/Completed) then one quest
        -- hyperlink per line, ending with a "--- Summary --- / Total:" line.
        -- Status comes from the active section; the quest ID from the |Hquest:ID:
        -- link. Collected into questStaging, swapped into entry.quests on finalize.
        if entry and entry.awaitingQuests then
            entry.questTimeout      = 0
            entry.questReplyArrived = true
            -- Quest lines carry a |Hquest:ID: link — match that FIRST so a quest
            -- whose title contains "Complete"/"Incomplete" isn't mistaken for a
            -- section header. Headers (no link) only set the current status.
            local id = tonumber(msg:match("|Hquest:(%d+):"))
            if id then
                entry.questStaging[#entry.questStaging + 1] = {
                    id     = id,
                    status = entry.questStatus,
                    name   = msg:match("%[(.-)%]"),   -- bracketed link title (see QUESTS_ITEM note)
                }
            elseif msg:find("Summary", 1, true) or msg:match("^%s*Total:") then
                CB_FinalizeQuestCollection(key, entry)
            elseif msg:find("Incomplet", 1, true) then
                entry.questStatus = "I"
            elseif msg:find("Complet", 1, true) then
                entry.questStatus = "C"
            end
            return
        end

        -- Current-formation reply: "formation ?" / no-arg answers "Formation: |cff00ff00<name>"
        -- (SetFormationAction → TellMaster). Strip color codes, cache the token, refresh the
        -- Commands-tab dropdowns that display it.
        if entry and strsub(msg, 1, 11) == "Formation: " then
            local clean = msg:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|h", ""):gsub("|r", "")
            local name  = clean:match("Formation:%s*(%a+)")
            if name then
                entry.formation = strlower(name)
                if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key, { formation = true }) end
            end
            return
        end

        -- Current-loot-strategy reply: "ll ?" answers "Loot strategy: <mode>" (normal/gray/all/
        -- disenchant, plus quest on a patched server); a whispered "ll <mode>" acks "Loot strategy
        -- set to <mode>". Both name what the bot is NOW on — an unpatched server answers "normal"
        -- to "ll quest" — so they overwrite the dropdown's optimistic value. Strip color codes,
        -- cache the lowercase token, refresh the Loot Quality dropdowns that display it.
        if entry and (strsub(msg, 1, 15) == "Loot strategy: " or strsub(msg, 1, 21) == "Loot strategy set to ") then
            local clean = msg:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|h", ""):gsub("|r", "")
            local mode  = clean:match("Loot strategy:%s*(%a+)") or clean:match("Loot strategy set to%s+(%a+)")
            if mode then
                entry.lootStrategy = strlower(mode)
                if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key, { loot = true }) end
            end
            return
        end

        if strsub(msg, 1, 12) ~= "Strategies: " then return end

        if entry then
            -- Known bot: response to a co?/nc? read (no-bridge mode, or a manual re-read).
            if entry.awaitingCo then
                entry.awaitingCo = false
                entry.class = NS.CB_ResolveClass(sender, entry.class)
                NS.CB_StoreCombat(entry, msg)
                if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key) end
                if entry.coVerifyOnly then
                    -- Combined "co +x,?" verify: consume only the combat reply.
                    entry.coVerifyOnly = nil
                else
                    entry.awaitingNc = true
                    NS.CB_SendBotCommand(entry.name, "nc ?")
                end
            elseif entry.awaitingNc then
                entry.awaitingNc = false
                NS.CB_StoreNonCombat(entry, msg)
                if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key) end
            end

        elseif NS.awaitingProbe[key] then
            -- No-bridge discovery: a probed party member replied, so it IS a bot.
            NS.awaitingProbe[key]  = nil
            NS.joinCandidates[key] = nil   -- confirmed; no longer awaiting a readiness whisper
            local class = NS.CB_ResolveClass(sender, "WARRIOR")
            entry = {
                name       = sender,
                class      = class,
                combat     = NS.CB_DefaultCombat(),
                nonCombat  = NS.CB_DefaultNonCombat(),
                classData  = NS.CB_DefaultClassData(class),
                awaitingNc = true,
            }
            CleanBot_PartyBots[key] = entry
            NS.CB_StoreCombat(entry, msg)
            NS.CB_SendBotCommand(sender, "nc ?")
            if CleanBotFrame:IsShown() then NS.CleanBot_RefreshTabs() end
        end
        return

    elseif event == "CHAT_MSG_ADDON" then
        local prefix, msg = ...
        if prefix ~= "MBOT" then return end

        if msg and strsub(msg, 1, 10) == "HELLO_ACK~" then
            -- HELLO_ACK drives the *real* state machine and is processed even when
            -- the override forces "absent", so /cbdebug bridge reset can restore the
            -- true state. CB_BridgeRequest below re-syncs via the effective path.
            NS.lastHelloAck = msg
            -- Hand the handshake to BridgeRpc.lua: it records protocol/name and arms the
            -- capability-collection state machine (CAPS_BEGIN/CAPS/CAPS_END follows).
            if NS.CB_ParseHelloAck then NS.CB_ParseHelloAck(msg) end
            if not NS.bridgeReady then
                NS.bridgeReady      = true
                NS.bridgeState      = "present"
                NS.bridgeDetecting  = false
                NS.loginPhaseActive = false  -- bridge handles discovery; no whisper-probe gating needed
                NS.joinCandidates   = {}
                -- Keep the Debug tab's "Auto (<state>)" label current.
                if NS.CB_RefreshDebugTab then NS.CB_RefreshDebugTab() end
                CB_BridgeRequest()
                NS.CleanBot_FetchLinkedAccounts()
            end

        elseif CB_EffectiveBridgeState() ~= "present" then
            -- Override forces the no-bridge path: ignore all inbound bridge data
            -- packets (ROSTER~/DETAIL~/STATE~/INV_*/QUESTS_*) so the cache is only
            -- ever populated via the whisper discovery path. Without this guard a
            -- real bridge would keep pushing strategy/inventory data and the
            -- "absent" simulation would be incomplete.
            return

        elseif msg and strsub(msg, 1, 7) == "ROSTER~" then
            -- One packet packs EVERY bot: "Name,classId,level,mapId,alive,hp,mana;Name2,…"
            -- (";"-separated records, ","-separated fields; classId = Player::getClass()).
            -- Seed each bot's identity + class here; DETAIL~/STATE~ fill in the rest.
            for record in gmatch(strsub(msg, 8), "[^;]+") do
                local name, r2  = NS.CB_SplitOnce(record, ",")
                local classId   = NS.CB_SplitOnce(r2, ",")
                if name ~= "" then
                    local key = strlower(name)
                    if not CleanBot_PartyBots[key] then
                        local class = CLASS_ID_TOKENS[tonumber(classId)] or "WARRIOR"
                        CleanBot_PartyBots[key] = {
                            name      = name,
                            class     = class,
                            combat    = NS.CB_DefaultCombat(),
                            nonCombat = NS.CB_DefaultNonCombat(),
                            classData = NS.CB_DefaultClassData(class),
                        }
                    end
                end
            end

        elseif msg and strsub(msg, 1, 7) == "DETAIL~" then
            local name, className = strmatch(msg, "^DETAIL~([^~]+)~[^~]+~[^~]+~([^~]+)~")
            if name and className then
                local classKey = strupper(className)
                classKey = gsub(classKey, "%s+", "")
                local key      = strlower(name)
                local existing = CleanBot_PartyBots[key]
                -- Bridge mode: strategy data arrives via GET~STATES (STATE~ packets),
                -- so DETAIL~ only establishes identity/class. Preserve any strategy
                -- data already parsed from an earlier STATE~ packet.
                CleanBot_PartyBots[key] = {
                    name      = name,
                    class     = classKey,
                    combat    = (existing and existing.combat)    or NS.CB_DefaultCombat(),
                    nonCombat = (existing and existing.nonCombat) or NS.CB_DefaultNonCombat(),
                    classData = (existing and existing.classData) or NS.CB_DefaultClassData(classKey),
                    inventory = existing and existing.inventory,
                    money     = existing and existing.money,
                }
            end
            if CleanBotFrame:IsShown() then
                NS.CleanBot_RefreshTabs()
            end

        elseif msg and strsub(msg, 1, 6) == "STATE~" then
            -- Legacy flat strategy snapshot for one bot: STATE~Name~combat~nonCombat
            -- (combat / nonCombat are ", "-separated strategy lists). Only sent by
            -- the server's legacy per-bot sender, which we no longer trigger (see
            -- CB_SendGetStates) — kept here in case anything else still sends it.
            NS.lastRawStates = msg
            local rest             = strsub(msg, 7)
            local name, r2         = NS.CB_SplitOnce(rest, "~")
            local combatStr, ncStr = NS.CB_SplitOnce(r2,   "~")
            CB_ApplyStateSnapshot(name, combatStr, ncStr)

        -- ── Framed strategy-state snapshot (chunked) ────────────────────
        -- Used instead of the legacy flat STATE~ opcode as of CB_SendGetStates
        -- sending a token: the server's legacy sender builds one packet per bot
        -- with its full combat+non-combat strategy list joined together, and
        -- SILENTLY DROPS (server-log only, nothing reaches the client) any bot
        -- whose combined list doesn't fit in one 255-byte addon message — which
        -- happens routinely for bots with many Wrath Unbound strategies active.
        -- The framed sender instead sends each strategy as its own small
        -- STATE_ITEM packet, so no single bot's data ever gets dropped for
        -- being too long overall.
        --   STATES_BEGIN~token~botCount              (bulk GET~STATES~token only)
        --   STATE_BEGIN~token~encodedName~cCount~ncCount
        --   STATE_ITEM~token~encodedName~C|N~index~encodedStrategyName  (0+ times)
        --   STATE_END~token~encodedName~cCount~ncCount
        --   STATES_END~token~botCount                (bulk GET~STATES~token only)
        elseif msg and strsub(msg, 1, 13) == "STATES_BEGIN~" then
            -- no-op; each bot's own STATE_BEGIN~ (below) resets its staging.

        elseif msg and strsub(msg, 1, 12) == "STATE_BEGIN~" then
            local rest = strsub(msg, 13)
            local _token, r2       = NS.CB_SplitOnce(rest, "~")
            local encodedName      = NS.CB_SplitOnce(r2, "~")
            local name = CB_UrlDecode(encodedName)
            NS.stateFrameStaging[strlower(name)] = { name = name, combat = {}, nonCombat = {} }

        elseif msg and strsub(msg, 1, 11) == "STATE_ITEM~" then
            local rest = strsub(msg, 12)
            local _token, r2        = NS.CB_SplitOnce(rest, "~")
            local encodedName, r3   = NS.CB_SplitOnce(r2, "~")
            local scope, r4         = NS.CB_SplitOnce(r3, "~")
            local _index, encodedStrategy = NS.CB_SplitOnce(r4, "~")
            local staging = NS.stateFrameStaging[strlower(CB_UrlDecode(encodedName))]
            if staging then
                local strategy = CB_UrlDecode(encodedStrategy)
                if scope == "C" then
                    staging.combat[#staging.combat + 1] = strategy
                elseif scope == "N" then
                    staging.nonCombat[#staging.nonCombat + 1] = strategy
                end
            end

        elseif msg and strsub(msg, 1, 10) == "STATE_END~" then
            local rest = strsub(msg, 11)
            local _token, r2  = NS.CB_SplitOnce(rest, "~")
            local encodedName = NS.CB_SplitOnce(r2, "~")
            local key = strlower(CB_UrlDecode(encodedName))
            local staging = NS.stateFrameStaging[key]
            if staging then
                NS.stateFrameStaging[key] = nil
                CB_ApplyStateSnapshot(staging.name, table.concat(staging.combat, ", "),
                    table.concat(staging.nonCombat, ", "))
            end

        elseif msg and strsub(msg, 1, 11) == "STATES_END~" then
            -- no-op; each bot's own STATE_END~ (above) already applied its snapshot.

        elseif msg and strsub(msg, 1, 10) == "INV_BEGIN~" then
            local rest = strsub(msg, 11)
            local name = NS.CB_SplitOnce(rest, "~")
            local key  = strlower(name)
            local entry = CleanBot_PartyBots[key]
            if entry then
                entry.inventory = { items = {} }
            end

        elseif msg and strsub(msg, 1, 12) == "INV_SUMMARY~" then
            local rest              = strsub(msg, 13)
            local name, r2          = NS.CB_SplitOnce(rest, "~")
            local _, r3             = NS.CB_SplitOnce(r2,   "~")  -- skip token
            local gold, r4          = NS.CB_SplitOnce(r3,   "~")
            local silver, r5        = NS.CB_SplitOnce(r4,   "~")
            local copper, r6        = NS.CB_SplitOnce(r5,   "~")
            local bagUsed, bagTotal = NS.CB_SplitOnce(r6,   "~")
            local key   = strlower(name)
            local entry = CleanBot_PartyBots[key]
            if entry then
                -- Money is a bot attribute, not an inventory item — stored separately
                -- so it can be displayed and accessed independently of the bag grid.
                entry.money = {
                    gold   = tonumber(gold)   or 0,
                    silver = tonumber(silver) or 0,
                    copper = tonumber(copper) or 0,
                }
                if entry.inventory then
                    entry.inventory.bagUsed  = tonumber(bagUsed)  or 0
                    entry.inventory.bagTotal = tonumber(bagTotal) or 0
                end
                if NS.CB_UpdateTabData then NS.CB_UpdateTabData(key) end
            end

        elseif msg and strsub(msg, 1, 9) == "INV_ITEM~" then
            local rest      = strsub(msg, 10)
            local name, r2  = NS.CB_SplitOnce(rest, "~")
            local _, encoded = NS.CB_SplitOnce(r2,  "~")   -- skip token
            local key   = strlower(name)
            local entry = CleanBot_PartyBots[key]
            if entry and entry.inventory then
                local item = NS.CB_ParseItemLine and NS.CB_ParseItemLine(encoded)
                if item then
                    local items = entry.inventory.items
                    items[#items + 1] = item
                end
            end

        elseif msg and strsub(msg, 1, 8) == "INV_END~" then
            local rest = strsub(msg, 9)
            local name = NS.CB_SplitOnce(rest, "~")
            local key  = strlower(name)
            local entry = CleanBot_PartyBots[key]
            if entry then entry.awaitingInventory = false end   -- bridge data landed
            local f    = NS.botInventoryFrames and NS.botInventoryFrames[key]
            if f and f:IsShown() then
                NS.CB_RenderInventory(key)
            elseif f and NS.CB_SetInventoryLoading then
                NS.CB_SetInventoryLoading(f, false)
            end

        -- ── Quest log packets ────────────────────────────────────────────
        -- Request: GET~QUESTS~ALL~botName~quests
        -- Packets: QUESTS_BEGIN~name~token~mode
        --          QUESTS_ITEM~name~token~mode~status~questID~questName
        --          QUESTS_END~name~token~mode
        -- status = "C" (complete) or "I" (incomplete). questName is URL-encoded, but the
        -- current bridge fills it with the questID again — see the handler note below.
        elseif msg and strsub(msg, 1, 13) == "QUESTS_BEGIN~" then
            local rest  = strsub(msg, 14)
            local name  = NS.CB_SplitOnce(rest, "~")
            local key   = strlower(name)
            local entry = CleanBot_PartyBots[key]
            if entry then
                entry.quests = {}
            end

        elseif msg and strsub(msg, 1, 12) == "QUESTS_ITEM~" then
            local rest              = strsub(msg, 13)
            local name,   r2        = NS.CB_SplitOnce(rest, "~")
            local _,      r3        = NS.CB_SplitOnce(r2,   "~")  -- skip token
            local _,      r4        = NS.CB_SplitOnce(r3,   "~")  -- skip mode
            local status, r5        = NS.CB_SplitOnce(r4,   "~")
            local questID, questName = NS.CB_SplitOnce(r5, "~")
            local key   = strlower(name)
            local entry = CleanBot_PartyBots[key]
            if entry and entry.quests then
                -- Needed by the Abandon button: the server's drop command matches by link
                -- or title, so a bot-only quest must be dropped by NAME, not id. The
                -- bridge currently sends the id AGAIN in the name field (MultiBotBridge
                -- SendQuestPacketsForBot: UrlEncodeField(to_string(questId))), so only a
                -- field that differs from the id is a real title (future-proofing).
                questName = CB_UrlDecode(questName)
                entry.quests[#entry.quests + 1] = {
                    id     = tonumber(questID),
                    status = status,
                    name   = (questName ~= "" and questName ~= questID) and questName or nil,
                }
            end

        elseif msg and strsub(msg, 1, 11) == "QUESTS_END~" then
            local rest = strsub(msg, 12)
            local name = NS.CB_SplitOnce(rest, "~")
            local key  = strlower(name)
            local f    = NS.botQuestFrames and NS.botQuestFrames[key]
            if f and f:IsShown() then
                if NS.CB_RenderQuests then NS.CB_RenderQuests(key) end
            end

        -- ── Inventory item sell result ───────────────────────────────
        -- Response to INVENTORY_ITEM_SELL packet:
        --   "INVENTORY_ITEM_SELL~Name~token~OK/ERR~reason~bag~slot~itemId~soldCount"
        elseif msg and strsub(msg, 1, 20) == "INVENTORY_ITEM_SELL~" then
            local rest = strsub(msg, 21)
            local name, r2   = NS.CB_SplitOnce(rest, "~")
            local token, r3  = NS.CB_SplitOnce(r2,    "~")
            local status, r4 = NS.CB_SplitOnce(r3,    "~")
            local reason, r5 = NS.CB_SplitOnce(r4,    "~")
            local bagStr, r6 = NS.CB_SplitOnce(r5,    "~")
            local slotStr, r7= NS.CB_SplitOnce(r6,    "~")
            local itemIdStr, soldCountStr = NS.CB_SplitOnce(r7, "~")
            local key = strlower(name)
            if NS.CB_OnInventorySellResult then
                NS.CB_OnInventorySellResult(key, name, token, status == "OK", reason,
                    tonumber(bagStr) or 0, tonumber(slotStr) or 0,
                    tonumber(itemIdStr) or 0, tonumber(soldCountStr) or 0)
            end

        -- ── Whole-bag item action result (SELL_GREY, etc.) ──────────────
        -- Response: "INVENTORY_ITEM_ACTION~Name~token~action~itemId~OK/ERR~reason~moved"
        elseif msg and strsub(msg, 1, 22) == "INVENTORY_ITEM_ACTION~" then
            local rest = strsub(msg, 23)
            local name, r2       = NS.CB_SplitOnce(rest, "~")
            local token, r3      = NS.CB_SplitOnce(r2,   "~")
            local _action, r4    = NS.CB_SplitOnce(r3,   "~")  -- echoed action, not needed here
            local _itemId, r5    = NS.CB_SplitOnce(r4,   "~")  -- always 0 for SELL_GREY
            local status, r6     = NS.CB_SplitOnce(r5,   "~")
            local reason, movedStr = NS.CB_SplitOnce(r6, "~")
            local key = strlower(name)
            local pending = NS.itemActionCallbacks[key]
            if pending and pending.token == token then
                NS.itemActionCallbacks[key] = nil
                if pending.callback then
                    pending.callback(status == "OK", reason, tonumber(movedStr) or 0)
                end
            end

        -- ── Exact (bag/slot-accurate) inventory result ──────────────────
        elseif msg and strsub(msg, 1, 16) == "INV_EXACT_BEGIN~" then
            -- no-op; state already initialized in CB_RequestInventoryExact

        elseif msg and strsub(msg, 1, 13) == "INV_ITEM_LOC~" then
            local rest = strsub(msg, 14)
            local name, r2          = NS.CB_SplitOnce(rest, "~")
            local token, r3         = NS.CB_SplitOnce(r2,   "~")
            local bagStr, r4        = NS.CB_SplitOnce(r3,   "~")
            local slotStr, r5       = NS.CB_SplitOnce(r4,   "~")
            local itemIdStr, r6     = NS.CB_SplitOnce(r5,   "~")
            local countStr, soulStr = NS.CB_SplitOnce(r6,   "~")
            local key = strlower(name)
            local await = NS.exactInventoryAwait[key]
            if await and await.token == token then
                local items = await.items
                items[#items + 1] = {
                    bag       = tonumber(bagStr) or 0,
                    slot      = tonumber(slotStr) or 0,
                    itemId    = tonumber(itemIdStr) or 0,
                    count     = tonumber(countStr) or 0,
                    soulbound = soulStr == "1",
                }
            end

        elseif msg and strsub(msg, 1, 16) == "INV_EXACT_ERROR~" then
            local rest = strsub(msg, 17)
            local name, r2      = NS.CB_SplitOnce(rest, "~")
            local token, reason = NS.CB_SplitOnce(r2,   "~")
            local key = strlower(name)
            local await = NS.exactInventoryAwait[key]
            if await and await.token == token then
                NS.exactInventoryAwait[key] = nil
                await.callback(nil, reason)
            end

        elseif msg and strsub(msg, 1, 14) == "INV_EXACT_END~" then
            local rest = strsub(msg, 15)
            local name, token = NS.CB_SplitOnce(rest, "~")
            local key = strlower(name)
            local await = NS.exactInventoryAwait[key]
            if await and await.token == token then
                NS.exactInventoryAwait[key] = nil
                await.callback(await.items, nil)
            end

        else
            -- Everything else belongs to the protocol layer (BridgeRpc.lua): CAPS_*, PONG,
            -- ERR, and the framed packets features subscribe to via NS.CB_OnBridgeTag.
            -- Keeping this the only fall-through means new endpoints need no edits here.
            if NS.CB_RpcInbound then NS.CB_RpcInbound(msg) end
        end

    elseif event == "CHAT_MSG_SYSTEM" then
        local msg = ...
        -- Self-bot live state: the server prints "Enable/Disable player botAI" on every
        -- toggle (addon, login auto-enable, or a manually typed command). This is the
        -- authoritative source of truth — drive tracking off it rather than assuming.
        local lower = msg and strlower(msg)
        if lower and lower:find("player botai", 1, true) then
            if lower:find("enable", 1, true) then
                -- First-ever detection: offer to set the auto-enable preference (once).
                if CleanBot_SavedVars and not CleanBot_SavedVars.selfBotPromptShown then
                    CleanBot_SavedVars.selfBotPromptShown = true
                    if not NS.manageSelf then StaticPopup_Show("CLEANBOT_SELFBOT_AUTO") end
                end
                NS.CB_SetSelfBotActive(true)
            elseif lower:find("disable", 1, true) then
                NS.CB_SetSelfBotActive(false)
            end
            return
        end

        -- Workaround: ".playerbots bot add/addaccount/login <name>" fails with
        -- "<cmd>: <Name> - player already logged in" when the character is already online —
        -- the server won't pull an online character into the group. Fall back to a normal
        -- party invite. The per-name system line carries the name, so this one handler covers
        -- every bot-add path (Invite by Name / Preset / Login Target / Invite Account, or a
        -- hand-typed command). Match the raw msg to keep the name's casing.
        if msg then
            local onlineName = msg:match("(%S+)%s*%-%s*[Pp]layer already logged in")
            if onlineName then
                InviteUnit(onlineName)
                NS.CB_Print(onlineName .. " was already online \226\128\148 sent a party invite instead.")
                return
            end
        end

        if NS.awaitingLinkedAccounts and msg and strlower(msg):find("linked accounts") then
            -- Header line received — start collecting account entries
            NS.awaitingLinkedAccounts   = false
            NS.collectingLinkedAccounts = true
            NS.linkedAccounts           = {}
        elseif NS.collectingLinkedAccounts then
            local name = msg and msg:match("^%-%s*(%S+)")
            if name then
                NS.linkedAccounts[#NS.linkedAccounts + 1] = name
            else
                -- Non-matching line signals end of the list
                NS.collectingLinkedAccounts = false
            end
        end

    elseif event == "PARTY_MEMBERS_CHANGED" or event == "RAID_ROSTER_UPDATE" then
        -- Either group-roster event drives detection/sync: party APIs read 0 while
        -- in a raid, so RAID_ROSTER_UPDATE is required to detect bots in a raid.
        if NS.bridgeState == "unknown" then
            CB_StartBridgeDetection()
        else
            NS.CB_RequestSync()
        end

    elseif event == "PLAYER_TARGET_CHANGED" then
        if NS.individualPanel and NS.individualPanel:IsShown() and NS.CleanBot_RefreshTabs then
            NS.CleanBot_RefreshTabs()
        end

    elseif event == "UNIT_INVENTORY_CHANGED" then
        -- Re-inspect ONLY the currently-viewed bot. Bots re-gear themselves
        -- constantly (looting, auto-equip), so reacting for every bound bot
        -- burns the ~6/10s NotifyInspect throttle and evicts the viewed bot's
        -- single-unit inspect cache — non-viewed bots get fresh data anyway
        -- when selected (SelectBot inspects on every selection).
        local unit = ...
        if unit and NS.tabList and NS.CB_QueueEquipRefresh then
            for _, info in ipairs(NS.tabList) do
                if info.unit == unit and info.key == NS.selectedBotKey then
                    NS.CB_QueueEquipRefresh({{ key = info.key, unit = unit }})
                    break
                end
            end
        end

    elseif event == "INSPECT_TALENT_READY" then
        -- 3.3.5a's inspect-data-ready event (there is no "INSPECT_READY"). Carries
        -- only `success`, not a unit id — Equip.lua maps it to the serialised
        -- in-flight inspect. Equipment is readable immediately once this fires.
        if NS.CB_OnInspectReady then
            NS.CB_OnInspectReady()
        end

    elseif event == "PLAYER_ENTERING_WORLD" then
        -- One-shot: reset bridge state at the first world entry (login),
        -- then stop listening so later zone/instance loads don't wipe the cache.
        self:UnregisterEvent("PLAYER_ENTERING_WORLD")

        -- Determine whether this is a fresh login or a /reload.
        -- PLAYER_LOGOUT does not fire on /reload, so sessionActive remaining true
        -- means the last session ended via reload rather than a proper logout.
        local isReload = CleanBot_SavedVars and CleanBot_SavedVars.sessionActive == true
        CleanBot_SavedVars.sessionActive = true

        NS.loginPhaseActive = not isReload  -- gate bot probing on fresh login only
        NS.joinCandidates   = {}
        -- New session, new bridge session: drop caps, in-flight requests and rate budgets
        -- so nothing from the previous connection can be acted on (BridgeRpc.lua).
        if NS.CB_ResetRpcState then NS.CB_ResetRpcState("relog") end
        -- The account's alt snapshot belongs to the old session too (AltArmy.lua).
        if NS.CB_AltArmyReset then NS.CB_AltArmyReset("relog") end
        NS.bridgeReady      = false
        NS.bridgeState      = "unknown"
        NS.bridgeDetecting  = false
        -- Keep the Debug tab's "Auto (<state>)" label current.
        if NS.CB_RefreshDebugTab then NS.CB_RefreshDebugTab() end
        NS.probed           = {}
        NS.awaitingProbe    = {}
        CleanBot_PartyBots  = {}

        -- Self-bot live state across the world entry:
        --   Fresh login — the character always spawns with self-bot OFF, so force it off
        --     (overriding any stale persisted value); auto-enable below re-toggles it.
        --   Reload — server state is preserved and no message re-fires, so keep the
        --     persisted NS.selfBotActive (restored at PLAYER_LOGIN) and re-apply it below.
        if not isReload then
            NS.selfBotActive = false
            if CleanBot_SavedVars then CleanBot_SavedVars.selfBotActive = false end
        end

        CB_StartBridgeDetection()
        -- The party/raid roster may not be query-able yet at login, so the call
        -- above can no-op (GetNum*Members == 0) and the roster event may have
        -- already fired during the loading screen. Retry a few times so being
        -- already in a group — especially a raid — is reliably detected.
        -- CB_StartBridgeDetection is idempotent (guards on state / in-progress), so extra
        -- calls are harmless once detection has begun.
        NS.CB_After(1, CB_StartBridgeDetection)
        NS.CB_After(3, CB_StartBridgeDetection)
        NS.CB_After(6, CB_StartBridgeDetection)

        -- Self-bot enable/restore (delayed so the player is in-world and detection has had
        -- a chance to start). `.playerbot bot self` is a pure toggle and the character
        -- spawns OFF, so it is sent ONLY on a fresh login — never on reload (which would
        -- turn it off). The "Enable player botAI" reply drives CB_SetSelfBotActive.
        if not isReload then
            if NS.manageSelf then
                NS.CB_After(2, function() SendChatMessage(".playerbot bot self", "SAY") end)
            end
        elseif NS.selfBotActive then
            -- Reload while active: re-seed the wiped cache without re-toggling the server.
            NS.CB_After(2, function() NS.CB_SetSelfBotActive(true) end)
        end

    elseif event == "PLAYER_LOGOUT" then
        -- Clear the flag so the next session is treated as a fresh login.
        if CleanBot_SavedVars then
            CleanBot_SavedVars.sessionActive = false
        end
    end
end)
