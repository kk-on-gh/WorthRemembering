local ns = WorthRemembering

local function isSecretValue(v)
	return issecretvalue and issecretvalue(v)
end

-- logs an entry when a player joins your party/raid. gated by autoTrack.enabled +
-- autoTrack.party.enabled, see ns.AUTO_TRACK_DEFS (Namespace.lua)

local function getCurrentPartyUnits()
	local units = {}
	local n = GetNumGroupMembers()
	if IsInRaid() then
		for i = 1, n do
			units[#units + 1] = "raid" .. i
		end
	elseif n > 0 then
		for i = 1, n - 1 do
			units[#units + 1] = "party" .. i
		end
	end
	return units
end

-- GUIDs seen in the group, for detecting a genuinely new join. keyed by GUID since it
-- resolves reliably unlike UnitName/UnitRace. only cleared when the group goes fully
-- empty, so one roster event with a slow-resolving member can't drop them and get
-- re-logged as a new join. not for "is partied" queries, see ns.IsPlayerPartied
local partyGUIDs = {}

-- when each GUID was first seen grouped this session, for the "quest" trigger's
-- minimum-time-grouped option (autoTrack.quest.minGroupedMinutes). cleared alongside
-- partyGUIDs
local partyJoinedAt = {}

-- guid -> key (false until it resolves) of everyone grouped as of the last roster update,
-- for Times Seen/Last Seen on joins and leaves. unlike partyGUIDs, a leave drops them,
-- so rejoining counts again (subject to the seen-count cooldown)
local presentKeys = {}

-- seeds partyGUIDs with whoever's already grouped at load, no entries logged for them.
-- otherwise a /reload resets this state and the next roster update looks like a batch
-- of fresh joins. seeded to 0 (always long enough) since we don't actually know when
-- an already-grouped member joined
for _, unit in ipairs(getCurrentPartyUnits()) do
	local guid = UnitGUID(unit)
	if guid then
		partyGUIDs[guid] = true
		partyJoinedAt[guid] = 0
		presentKeys[guid] = false
	end
end

-- lets NearbyWindow skip partied players (sound alert and list). computed live, not
-- from partyGUIDs above, since that only updates on GROUP_ROSTER_UPDATE and would miss
-- someone already partied before the first roster event (e.g. across a /reload)
-- this gets asked once per nearby player on every nameplate change, so the roster's keys
-- are cached: rebuilt on any roster change, and at most once a second otherwise (catches
-- a member whose name hadn't resolved yet at the last rebuild)
local partiedKeys, partiedKeysBuiltAt = nil, 0

function ns.IsPlayerPartied(key)
	local now = GetTime()
	if not partiedKeys or now - partiedKeysBuiltAt > 1 then
		partiedKeys = {}
		partiedKeysBuiltAt = now
		for _, unit in ipairs(getCurrentPartyUnits()) do
			local identity = ns.IdentifyUnit(unit)
			if identity then
				partiedKeys[identity.key] = true
			end
		end
	end
	return partiedKeys[key] == true
end

local function logAuto(key, identity, unit, source, repGain, note)
	if not identity or ns.IsIgnored(key, "auto", identity.guid) then
		return
	end
	ns.TouchIdentity(key, identity)
	local entry = ns.CaptureContext(unit)
	entry.delta = (repGain and repGain ~= 0) and repGain or nil
	entry.source = source
	if note and note ~= "" then
		entry.text = ns.FillPlaceholders(note, entry)
	end
	ns.AddEntry(key, identity, entry)
	ns.RefreshAllTabs()
end

-- joining your group bumps Last Seen and Times Seen; leaving only bumps Last Seen
local function markGroupSeen(key, counts)
	if not key or not ns.GetPlayerRecord(key, false) then
		return false
	end
	ns.TouchLastSeen(key, true)
	if counts then
		ns.IncrementSeenCount(key, true)
	end
	return true
end

local function onRosterUpdate()
	local settings = ns.GetSettings().autoTrack
	local option = settings.party

	local units = getCurrentPartyUnits()
	local nowPresent, changed = {}, false
	for _, unit in ipairs(units) do
		local guid = UnitGUID(unit)
		if guid and not UnitIsUnit(unit, "player") then
			local identity = ns.IdentifyUnit(unit)
			nowPresent[guid] = identity and identity.key or presentKeys[guid] or false
			if not partyGUIDs[guid] then
				partyGUIDs[guid] = true
				partyJoinedAt[guid] = time()
				if identity and settings.enabled and option.enabled then
					logAuto(identity.key, identity, unit, "auto-party", option.repGain, option.note)
				end
			end
			if presentKeys[guid] == nil and identity then
				changed = markGroupSeen(identity.key, true) or changed
			end
		end
	end
	for guid, key in pairs(presentKeys) do
		if nowPresent[guid] == nil and key then
			changed = markGroupSeen(key, false) or changed
		end
	end
	presentKeys = nowPresent
	if changed then
		ns.RefreshAllTabs()
	end

	if #units == 0 then
		-- fully ungrouped: only point tracking resets, rejoining later counts as fresh joins
		partyGUIDs = {}
		partyJoinedAt = {}
	end
end

-- GROUP_ROSTER_UPDATE fires for any change, not just joins/leaves, often several times
-- per real change. debounced to the last event so we don't diff against a mid-burst
-- tick where identity hasn't resolved yet
local pendingRosterUpdate

local frame = CreateFrame("Frame")
ns.GateEvents(frame, { "GROUP_ROSTER_UPDATE" }, function(_, event)
	if event == "GROUP_ROSTER_UPDATE" then
		partiedKeys = nil
		if pendingRosterUpdate then
			pendingRosterUpdate:Cancel()
		end
		pendingRosterUpdate = C_Timer.NewTimer(0.5, onRosterUpdate)
	end
end)

-- last log time per grouped player, session-only, independent of lastEmoteAt
local lastQuestAt = {}

local function logQuestForParty(option)
	local units = getCurrentPartyUnits()
	local cooldownSeconds = (option.cooldownMinutes or 30) * 60
	local minGroupedSeconds = (option.minGroupedMinutes or 0) * 60
	local now = time()
	for _, unit in ipairs(units) do
		local identity = ns.IdentifyUnit(unit)
		if identity then
			local joinedAt = identity.guid and partyJoinedAt[identity.guid]
			local longEnoughGrouped = minGroupedSeconds == 0 or (joinedAt and (now - joinedAt) >= minGroupedSeconds)
			if longEnoughGrouped then
				local lastLoggedAt = lastQuestAt[identity.key]
				if not lastLoggedAt or (now - lastLoggedAt) >= cooldownSeconds then
					lastQuestAt[identity.key] = now
					logAuto(identity.key, identity, unit, "auto-quest", option.repGain, option.note)
				end
			end
		end
	end
end

-- logs for every current party/raid member when you turn in a quest while grouped with
-- them. QUEST_TURNED_IN only tells us that you turned one in, not who else did, so this
-- can't tell whether they were actually along for that specific quest
local function onQuestTurnedIn()
	local settings = ns.GetSettings().autoTrack
	local option = settings.quest
	if not (settings.enabled and option.enabled) then
		return
	end

	ns.RunEntryBatch(function()
		logQuestForParty(option)
	end)
end

local questFrame = CreateFrame("Frame")
ns.GateEvents(questFrame, { "QUEST_TURNED_IN" }, onQuestTurnedIn)

-- RESURRECT_REQUEST gives a bare name only, no unit token. you're dead so your target
-- could be anyone, resolved the same way /wr resolves a typed name: target first, then
-- nameplate, else name-only
local function onResurrectRequest(name)
	if not name or isSecretValue(name) or name == "" then
		return
	end

	local settings = ns.GetSettings().autoTrack
	local option = settings.rez
	if not (settings.enabled and option.enabled) then
		return
	end

	local first, last = ns.SplitNameSuffix(name)
	local identity, unit = ns.ResolveDisplayName(first, last)
	logAuto(identity.key, identity, unit, "auto-rez", option.repGain, option.note)
end

local rezFrame = CreateFrame("Frame")
ns.GateEvents(rezFrame, { "RESURRECT_REQUEST" }, function(_, _, name)
	onResurrectRequest(name)
end)

-- retail fires CHAT_MSG_EMOTE for keyword emotes (/wave, /thank, /dance) and
-- CHAT_MSG_TEXT_EMOTE for custom /e text. confirmed live: wave/thank/bow come through
-- CHAT_MSG_TEXT_EMOTE instead. no "directed at you" flag either way, just
-- rendered text: "<name> waves at you." vs "<name> waves." registered on both events in
-- case something else uses the standard channel. matched against autoTrack.emoteRules

-- last log time per rule per player, session-only: waving then thanking the same player
-- logs both, each on its own rule's cooldown. weak keys so deleted rules drop out
local lastEmoteAt = setmetatable({}, { __mode = "k" })

local function onChatEmote(text, playerName, guid)
	-- chat payloads are secret inside instances
	if not text or not playerName or isSecretValue(text) or isSecretValue(playerName) or playerName == "" then
		return
	end
	-- a self-performed emote comes through with a blank playerName on Forever
	-- (confirmed live), not your own name, so the name check below never catches it.
	-- guid does identify you correctly, so check that too.
	if playerName == ns.GetMyFullName() or (guid and guid == UnitGUID("player")) then
		return
	end

	local settings = ns.GetSettings().autoTrack
	if not settings.enabled or not settings.emoteRules then
		return
	end

	-- "you" as a whole word anywhere, since "at you" phrasing varies. free-form /e text
	-- also routes through this event, so a custom emote can rarely false-positive
	local lower = text:lower()
	local saysYou = lower:match("%f[%a]you%f[%A]") ~= nil

	for _, rule in ipairs(settings.emoteRules) do
		local match = rule.match and rule.match:lower()
		if rule.enabled and match and match ~= "" and (saysYou or not rule.requireYou)
			and lower:find(match, 1, true) then
			local first, last = ns.SplitNameSuffix(playerName)
			local identity, unit = ns.ResolveDisplayName(first, last)
			local perPlayer = lastEmoteAt[rule]
			if not perPlayer then
				perPlayer = {}
				lastEmoteAt[rule] = perPlayer
			end
			local now = time()
			local lastLoggedAt = perPlayer[identity.key]
			if not lastLoggedAt or (now - lastLoggedAt) >= (rule.cooldownMinutes or 5) * 60 then
				perPlayer[identity.key] = now
				logAuto(identity.key, identity, unit, "auto-emote", rule.repGain, rule.note)
			end
			return
		end
	end
end

local emoteFrame = CreateFrame("Frame")
ns.GateEvents(emoteFrame, { "CHAT_MSG_EMOTE", "CHAT_MSG_TEXT_EMOTE" }, function(_, _, text, playerName, ...)
	-- scanned by pattern instead of a fixed arg position: this event's trailing args
	-- don't match the documented order on this server (confirmed live, see the
	-- playerName issue above), but a GUID always looks like "Player-...".
	local guid
	for i = 1, select("#", ...) do
		local value = select(i, ...)
		if type(value) == "string" and not isSecretValue(value) and value:find("^Player%-") then
			guid = value
			break
		end
	end
	onChatEmote(text, playerName, guid)
end)

-- "Buffed me": a helpful aura freshly applied by a non-partied player, via
-- UNIT_AURA's own addedAuras payload. aura.sourceUnit only resolves when the caster has
-- a live unit token (target, or a visible nameplate), so this misses out-of-range casts.
local lastBuffAt = {}
local buffQuietUntil = 0

local function considerBuffAura(aura)
	if GetTime() < buffQuietUntil then
		return
	end
	if not aura or type(aura) ~= "table" or isSecretValue(aura) then
		return
	end
	if isSecretValue(aura.isHelpful) or not aura.isHelpful then
		return
	end

	local src = aura.sourceUnit
	if isSecretValue(src) or type(src) ~= "string" then
		return
	end
	if UnitIsUnit(src, "player") then
		return
	end
	if UnitInParty(src) or UnitInRaid(src) then
		return
	end

	local settings = ns.GetSettings().autoTrack
	local option = settings.buff
	if not (settings.enabled and option.enabled) then
		return
	end

	local identity = ns.IdentifyUnit(src)
	if not identity then
		return
	end

	local cooldownSeconds = (option.cooldownMinutes or 5) * 60
	local now = time()
	local lastLoggedAt = lastBuffAt[identity.key]
	if lastLoggedAt and (now - lastLoggedAt) < cooldownSeconds then
		return
	end
	lastBuffAt[identity.key] = now

	logAuto(identity.key, identity, src, "auto-buff", option.repGain, option.note)
end

local function onPlayerAura(unit, info)
	if unit ~= "player" then
		return
	end
	-- a full list rebuild (zoning/login) reports existing auras as "added" too
	if not info or type(info) ~= "table" or isSecretValue(info) then
		return
	end
	if isSecretValue(info.isFullUpdate) or info.isFullUpdate then
		return
	end
	local added = info.addedAuras
	if not added or type(added) ~= "table" or isSecretValue(added) then
		return
	end
	for _, aura in ipairs(added) do
		considerBuffAura(aura)
	end
end

local auraFrame = CreateFrame("Frame")
ns.GateEvents(auraFrame, { { "UNIT_AURA", "player" }, "PLAYER_ENTERING_WORLD" }, function(_, event, unit, info)
	if event == "PLAYER_ENTERING_WORLD" then
		buffQuietUntil = GetTime() + 3
		return
	end
	pcall(onPlayerAura, unit, info)
end)

-- duel results only come through as a CHAT_MSG_SYSTEM line built from these global
-- strings (confirmed live). patterns are built from the strings themselves so they
-- follow the client's locale. %1$s is the winner in both, %2$s the loser
local function buildFormatPattern(fmt)
	if type(fmt) ~= "string" then
		return nil
	end
	local order, nextIndex = {}, 1
	local tokenized = fmt:gsub("%%(%d)%$s", function(n)
		order[#order + 1] = tonumber(n)
		return "\001"
	end)
	tokenized = tokenized:gsub("%%s", function()
		order[#order + 1] = nextIndex
		nextIndex = nextIndex + 1
		return "\001"
	end)
	local escaped = tokenized:gsub("[%%%^%$%(%)%.%[%]%*%+%-%?]", "%%%0")
	return "^" .. escaped:gsub("\001", "(.+)") .. "$", order
end

local DUEL_PATTERNS = {}
for _, fmt in ipairs({ DUEL_WINNER_KNOCKOUT, DUEL_WINNER_RETREAT }) do
	local pattern, order = buildFormatPattern(fmt)
	if pattern then
		DUEL_PATTERNS[#DUEL_PATTERNS + 1] = { pattern = pattern, order = order }
	end
end

-- your own name comes through bare (no realm/surname) when it matches yours
local function isMyName(fullName)
	local first, suffix = ns.SplitNameSuffix(fullName)
	local myName, mySuffix = UnitName("player")
	if first ~= myName then
		return false
	end
	return not suffix or suffix == mySuffix or suffix == (GetNormalizedRealmName and GetNormalizedRealmName())
end

local lastDuelAt = {}

local function onSystemMessage(msg)
	if type(msg) ~= "string" or isSecretValue(msg) then
		return
	end

	local winner, loser
	for _, def in ipairs(DUEL_PATTERNS) do
		local captures = { msg:match(def.pattern) }
		if #captures == #def.order and #captures >= 2 then
			local args = {}
			for i, index in ipairs(def.order) do
				args[index] = captures[i]
			end
			winner, loser = args[1], args[2]
			break
		end
	end
	if not winner or not loser then
		return
	end

	local settings = ns.GetSettings().autoTrack
	local option = settings.duel
	if not (settings.enabled and option.enabled) then
		return
	end

	local result, opponent
	if isMyName(winner) then
		result, opponent = option.victoryText or "", loser
	elseif isMyName(loser) then
		result, opponent = option.lossText or "", winner
	else
		return
	end

	local first, last = ns.SplitNameSuffix(opponent)
	local identity, unit = ns.ResolveDisplayName(first, last)
	local cooldownSeconds = (option.cooldownMinutes or 5) * 60
	local now = time()
	if lastDuelAt[identity.key] and (now - lastDuelAt[identity.key]) < cooldownSeconds then
		return
	end
	lastDuelAt[identity.key] = now

	local note = option.note and option.note:gsub("{{%s*(%a+)%s*}}", function(placeholder)
		if placeholder:lower() == "duelresult" then
			return result
		end
	end)
	logAuto(identity.key, identity, unit, "auto-duel", option.repGain, note)
end

local systemFrame = CreateFrame("Frame")
ns.GateEvents(systemFrame, { "CHAT_MSG_SYSTEM" }, function(_, _, msg)
	pcall(onSystemMessage, msg)
end)

-- "completing" a dungeon/raid is approximated as leaving it, not a boss-kill event:
-- classic doesn't expose a reliable encounter-complete signal across every instance, but
-- everyone leaving together after a run is close enough. instanceID (from
-- GetInstanceInfo, not just the zone name) is tracked rather than just inInstance/zone,
-- so stepping out to repair and porting back into the SAME still-active instance doesn't
-- look like a fresh run.
local currentInstanceID
local currentInstanceName
local dungeonStartLogged = false

-- identity + context for every current party/raid member, captured together while their
-- unit tokens are still valid. used by both auto-log and the survey popup so each party
-- member's context (their level, etc) is resolved once, not re-derived per feature.
local function snapshotPartyMembers()
	local members = {}
	for _, unit in ipairs(getCurrentPartyUnits()) do
		local identity = ns.IdentifyUnit(unit)
		if identity then
			members[#members + 1] = { identity = identity, context = ns.CaptureContext(unit) }
		end
	end
	return members
end

local function logDungeonEntries(members, instanceName, option)
	for _, member in ipairs(members) do
		if not ns.IsIgnored(member.identity.key, "auto", member.identity.guid) then
			ns.TouchIdentity(member.identity.key, member.identity)
			-- member.context's own zone is whatever GetZoneText() said at snapshot time,
			-- which on the completion path is already back outside the instance by then.
			-- overridden with the instance name captured at entry so {{loc}} in the note
			-- reads as the dungeon/raid, not wherever everyone ended up.
			local entry = {}
			for k, v in pairs(member.context) do
				entry[k] = v
			end
			entry.zone = instanceName
			entry.delta = (option.repGain and option.repGain ~= 0) and option.repGain or nil
			entry.source = "auto-dungeon"
			if option.note and option.note ~= "" then
				entry.text = ns.FillPlaceholders(option.note, entry)
			end
			ns.AddEntry(member.identity.key, member.identity, entry)
		end
	end
end

local function logDungeonForParty(members, instanceName, option)
	ns.RunEntryBatch(function()
		logDungeonEntries(members, instanceName, option)
	end)
	ns.RefreshAllTabs()
end

local function onInstanceTransition()
	-- auto-log follows the auto-add master switch, the survey (manual) doesn't. instance
	-- tracking itself keeps running so re-enabling mid-run doesn't misread the next exit
	local settings = ns.GetSettings().dungeonTracking
	local autoLogEnabled = ns.GetSettings().autoTrack.enabled and settings.autoLog.enabled
	local surveyEnabled = settings.survey.enabled
	local inInstance, instanceType = IsInInstance()

	if inInstance and (instanceType == "party" or instanceType == "raid") then
		local name, _, _, _, _, _, _, instanceID = GetInstanceInfo()
		if instanceID ~= currentInstanceID then
			currentInstanceID = instanceID
			currentInstanceName = name
			dungeonStartLogged = false
		end
		if autoLogEnabled and not settings.autoLog.onlyOnCompletion and not dungeonStartLogged then
			dungeonStartLogged = true
			logDungeonForParty(snapshotPartyMembers(), currentInstanceName, settings.autoLog)
		end
	elseif currentInstanceID then
		-- dying releases to a graveyard outside the instance, same signal as leaving
		if UnitIsDeadOrGhost("player") then
			return
		end

		-- snapshotted once, used by whichever of the two features (both, either, or
		-- neither) is actually enabled, rather than re-deriving it per feature
		local needMembers = (autoLogEnabled and settings.autoLog.onlyOnCompletion) or surveyEnabled
		local members = needMembers and snapshotPartyMembers() or nil

		if autoLogEnabled and settings.autoLog.onlyOnCompletion then
			logDungeonForParty(members, currentInstanceName, settings.autoLog)
		end
		if surveyEnabled and members and ns.ShowDungeonSurveyPrompt then
			local surveyMembers = {}
			for _, member in ipairs(members) do
				if not ns.IsIgnored(member.identity.key, "survey", member.identity.guid) then
					surveyMembers[#surveyMembers + 1] = member
				end
			end
			if #surveyMembers > 0 then
				ns.ShowDungeonSurveyPrompt(surveyMembers, currentInstanceName)
			end
		end

		currentInstanceID = nil
		currentInstanceName = nil
		dungeonStartLogged = false
	end
end

local instanceFrame = CreateFrame("Frame")
ns.GateEvents(instanceFrame, { "PLAYER_ENTERING_WORLD" }, onInstanceTransition)

-- a run interrupted by disabling isn't finished later: no completion log or survey
ns.OnSuppressionChanged(function(now, stateChanged)
	if now and stateChanged then
		currentInstanceID = nil
		currentInstanceName = nil
		dungeonStartLogged = false
	end
end)
