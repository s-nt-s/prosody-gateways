local json = require "util.json"
local jid = require "prosody.util.jid"

local aliases_file = module:get_option_string(
    "roster_aliases_file",
    "/var/lib/prosody/roster-names.json"
)
local nick_namespace = "http://jabber.org/protocol/nick"
local occupant_aliases = {}
module:log("info", "participant_aliases loaded on host %s", module.host)

local function load_aliases()
    local file = io.open(aliases_file, "r")
    if not file then
        return {}
    end
    local content = file:read("*a")
    file:close()
    local decoded, err = json.decode(content)
    if type(decoded) == "table" then
        return decoded
    end
    module:log("error", "Could not read %s: %s", aliases_file, err or "invalid JSON")
    return {}
end

local function find_alias(aliases, item, stanza)
    local bare_jid = item and item.attr.jid
    if bare_jid then
        local normalized_jid = jid.prep(jid.bare(bare_jid))
        local alias = aliases[bare_jid]
            or aliases[jid.bare(bare_jid)]
            or (normalized_jid and aliases[normalized_jid])
        if alias then
            return alias, bare_jid
        end
    end
    if not bare_jid and stanza.attr.from then
        local _, room_host, participant_resource = jid.split(stanza.attr.from)
        if room_host and participant_resource then
            bare_jid = participant_resource .. "@" .. room_host
            if aliases[bare_jid] then
                return aliases[bare_jid], bare_jid
            end
        end
    end
    if item and item.attr.jid then
        local normalized_item_jid = jid.prep(jid.bare(item.attr.jid))
        if normalized_item_jid then
            for alias_jid, candidate in pairs(aliases) do
                local normalized_alias_jid = jid.prep(jid.bare(alias_jid))
                if normalized_alias_jid == normalized_item_jid then
                    return candidate, item.attr.jid
                end
            end
        end
    end
    return nil, bare_jid
end

local function set_stanza_nick(stanza, alias)
    local user_nick = stanza:get_child("nick", nick_namespace)
    if user_nick then
        user_nick[1] = alias
    else
        stanza:tag("nick", { xmlns = nick_namespace })
            :text(alias)
            :up()
    end
end

local function split_occupant_jid(occupant_jid)
    if not occupant_jid then
        return nil
    end
    return occupant_jid:match("^([^/]+)/(.+)$")
end

local function apply_participant_alias(event)
    local stanza = event.stanza
    if not event.origin or event.origin.type ~= "component" then
        return
    end
    local room_jid, original_nick = split_occupant_jid(stanza.attr.from)
    local muc_user = stanza:get_child(
        "x", "http://jabber.org/protocol/muc#user"
    )
    local item = muc_user and muc_user:get_child("item")
    local participant_host
    if item and item.attr.jid then
        local _, host = jid.split(item.attr.jid)
        participant_host = host
    end
    -- Keep the account's own MUC nick unchanged. Some gateways require the
    -- self-presence resource to match the nick used in the join request.
    if participant_host == module.host then
        return
    end
    local alias, bare_jid = find_alias(load_aliases(), item, stanza)
    local room_occupant_aliases = room_jid and occupant_aliases[room_jid]
    if stanza.attr.type == "unavailable" and original_nick
        and room_occupant_aliases and room_occupant_aliases[original_nick] then
        alias = { name = room_occupant_aliases[original_nick] }
    end
    if type(alias) ~= "table"
        or alias.name == json.null
        or type(alias.name) ~= "string" then
        return
    end
    if room_jid and original_nick then
        if stanza.attr.type == "unavailable" then
            if room_occupant_aliases then
                room_occupant_aliases[original_nick] = nil
            end
        else
            room_occupant_aliases = room_occupant_aliases or {}
            occupant_aliases[room_jid] = room_occupant_aliases
            room_occupant_aliases[original_nick] = alias.name
        end
    end
    if item then
        item.attr.nick = alias.name
    end
    -- MUC clients use the occupant JID resource as the displayed nick. The
    -- WhatsApp room node (#id) is part of the bare JID and remains unchanged.
    local from_room = stanza.attr.from and stanza.attr.from:match("^([^/]+)")
    if from_room then
        stanza.attr.from = from_room .. "/" .. alias.name
    end
    set_stanza_nick(stanza, alias.name)
    module:log("info", "Participant alias applied: %s -> %s", bare_jid or "nil", alias.name)
end

local function apply_groupchat_alias(event)
    local stanza = event.stanza
    if not event.origin or event.origin.type ~= "component"
        or stanza.attr.type ~= "groupchat" or not stanza.attr.from then
        return
    end

    local room_jid, occupant_nick = split_occupant_jid(stanza.attr.from)
    if not room_jid or not occupant_nick then
        return
    end
    local aliases_for_room = occupant_aliases[room_jid]
    local alias = aliases_for_room and aliases_for_room[occupant_nick]
    if not alias then
        return
    end

    stanza.attr.from = room_jid .. "/" .. alias
    set_stanza_nick(stanza, alias)
end

module:hook("presence/full", apply_participant_alias, 100)
module:hook("presence/bare", apply_participant_alias, 100)
module:hook("presence/host", apply_participant_alias, 100)
module:hook("message/bare", apply_groupchat_alias, 100)
module:hook("message/full", apply_groupchat_alias, 100)
