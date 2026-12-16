local lfs = require "lfs"
local st = require "prosody.util.stanza"
local jid = require "prosody.util.jid"
local base64 = require "prosody.util.encodings".base64
local hashes = require "prosody.util.hashes"
local roster_manager = require "prosody.core.rostermanager"

local avatar_path = module:get_option_path("avatar_path", "/var/lib/prosody/avatar")
local gateway_hosts = module:get_option_array("gateway_hosts", {})
local gateway_host_set = {}
for _, host in ipairs(gateway_hosts) do
    gateway_host_set[host:lower()] = true
end

local data_ns = "urn:xmpp:avatar:data"
local metadata_ns = "urn:xmpp:avatar:metadata"
local pubsub_ns = "http://jabber.org/protocol/pubsub"
local pubsub_event_ns = "http://jabber.org/protocol/pubsub#event"
local muc_user_ns = "http://jabber.org/protocol/muc#user"
local vcard_update_ns = "vcard-temp:x:update"
local vcard_ns = "vcard-temp"

-- Maps MUC occupant JIDs (room@component/nick) to the real contact JID
-- exposed by the gateway in muc#user <item jid='...'>.
local occupant_contacts = {}

module:log("info", "Gateway avatar override loaded; directory=%s; gateways=%s",
    avatar_path, table.concat(gateway_hosts, ", "))

local function find_avatar(folder, user)
    if not user or user:find("/", 1, true) or user:find("\\", 1, true) or user:find("%z") then
        return nil
    end

    local directory = avatar_path .. "/" .. folder
    local path = directory .. "/" .. user .. ".png"
    if lfs.attributes(path, "mode") == "file" then
        module:log("debug", "Found %s PNG avatar for %s: %s", folder, user, path)
        return path
    end
    module:log("debug", "No %s PNG avatar for %s; checked %s", folder, user, path)
end

local function static_avatar(folder, user_jid)
    local user = jid.bare(user_jid)
    local path = find_avatar(folder, user)
    if not path then
        return nil
    end

    local file = io.open(path, "rb")
    if not file then
        module:log("warn", "Could not open avatar file %s", path)
        return nil
    end
    local data = file:read("*a")
    file:close()
    if not data or #data == 0 then
        module:log("warn", "Avatar file is empty: %s", path)
        return nil
    end

    return {
        id = hashes.sha1(data, true),
        path = path,
        bytes = #data,
        content_type = "image/png",
        encoded = base64.encode(data),
    }
end

local function avatar_item(avatar, node, item_id)
    local item = st.stanza("item", { xmlns = pubsub_ns, id = item_id or avatar.id })
    if node == data_ns then
        item:tag("data", { xmlns = data_ns }):text(avatar.encoded):up()
    else
        item:tag("metadata", { xmlns = metadata_ns })
            :tag("info", {
                bytes = tostring(avatar.bytes),
                id = avatar.id,
                type = avatar.content_type,
            }):up():up()
    end
    return item
end

local function avatar_reply(request, avatar, node, origin, item_id)
    local response = st.reply(request)
    response:tag("pubsub", { xmlns = pubsub_ns })
        :tag("items", { node = node })
        :add_child(avatar_item(avatar, node, item_id))
    origin.send(response)
end

local function avatar_event_item(avatar)
    local item = st.stanza("item", { xmlns = pubsub_event_ns, id = avatar.id })
    item:tag("metadata", { xmlns = metadata_ns })
        :tag("info", {
            bytes = tostring(avatar.bytes),
            id = avatar.id,
            type = avatar.content_type,
        }):up():up()
    return item
end

local function avatar_metadata_payload(avatar)
    return st.stanza("metadata", { xmlns = metadata_ns })
        :tag("info", {
            bytes = tostring(avatar.bytes),
            id = avatar.id,
            type = avatar.content_type,
        }):up()
end

local function contact_jid_for(destination)
    return occupant_contacts[destination]
        or occupant_contacts[jid.bare(destination)]
        or destination
end

local function handle_muc_presence(event)
    local stanza = event.stanza
    local origin = event.origin
    if not origin or origin.type ~= "component" or not stanza.attr.from then
        return
    end

    local occupant_jid = stanza.attr.from
    local _, room_host, resource = jid.split(occupant_jid)
    if not room_host or not resource or not gateway_host_set[room_host:lower()] then
        return
    end

    local muc_user = stanza:get_child("x", muc_user_ns)
    local muc_item = muc_user and muc_user:get_child("item")
    local real_jid = muc_item and muc_item.attr.jid
    if not real_jid then
        module:log("debug", "MUC occupant %s has no real JID in muc#user item", occupant_jid)
        return
    end

    real_jid = jid.bare(real_jid)
    occupant_contacts[occupant_jid] = real_jid
    occupant_contacts[jid.bare(occupant_jid)] = real_jid
    module:log("info", "Mapped MUC occupant %s to gateway contact %s", occupant_jid, real_jid)

    local custom = static_avatar("custom", real_jid)
    if not custom then
        module:log("debug", "No custom avatar for MUC occupant %s mapped to %s", occupant_jid, real_jid)
        return
    end

    -- Keep the contact JID mapping private; only replace the avatar payloads.
    stanza:remove_children("metadata", metadata_ns)
    stanza:add_child(avatar_metadata_payload(custom))

    stanza:remove_children("x", vcard_update_ns)
    stanza:tag("x", { xmlns = vcard_update_ns })
        :tag("photo"):text(custom.id):up():up()

    module:log("info", "Rewrote MUC participant avatar %s -> %s (id=%s)",
        occupant_jid, custom.path, custom.id)
end

local function send_avatar_metadata_notification(user_jid, recipient, avatar, origin)
    local notification = st.message({
        type = "headline",
        from = user_jid,
        to = recipient,
    })
    notification:tag("event", { xmlns = pubsub_event_ns })
        :tag("items", { node = metadata_ns })
        :add_child(avatar_event_item(avatar)):up():up()
    origin.send(notification)
    module:log("info", "Sent refreshed avatar metadata for %s to %s (id=%s)",
        user_jid, recipient, avatar.id)
end

local function refresh_roster_avatar_metadata(event)
    local session = event.origin
    if not session or session.type ~= "c2s" or not session.username or not session.host
        or not session.full_jid then
        return
    end

    local roster = roster_manager.load_roster(session.username, session.host)
    if not roster then
        return
    end

    for contact_jid, item in pairs(roster) do
        if type(contact_jid) == "string" and type(item) == "table" then
            local _, contact_host = jid.split(contact_jid)
            if contact_host and gateway_host_set[contact_host:lower()] then
                local custom = static_avatar("custom", contact_jid)
                if custom then
                    send_avatar_metadata_notification(
                        jid.bare(contact_jid),
                        session.full_jid,
                        custom,
                        session
                    )
                end
            end
        end
    end
end

local function rewrite_avatar_notification(event)
    local stanza = event.stanza
    local sender = stanza.attr.from
    if not sender then
        return
    end
    local _, sender_host = jid.split(sender)
    if not sender_host or not gateway_host_set[sender_host:lower()] then
        return
    end

    local pubsub_event = stanza:get_child("event", pubsub_event_ns)
    if not pubsub_event then
        return
    end
    for items in pubsub_event:childtags("items", pubsub_event_ns) do
        if items.attr.node == metadata_ns then
            local custom = static_avatar("custom", sender)
            if not custom then
                return
            end
            items:maptags(function(tag)
                if tag.name == "item" then
                    return nil
                end
                return tag
            end)
            items:add_child(avatar_event_item(custom))
            module:log("info", "Rewrote PEP avatar metadata notification for %s to custom avatar %s (id=%s)",
                jid.bare(sender), custom.path, custom.id)
            return
        end
    end
end

local function handle_avatar_iq(event)
    local request = event.stanza
    local origin = event.origin
    if request.attr.type ~= "get" or not origin or origin.type ~= "c2s" then
        return
    end

    local destination = request.attr.to
    if not destination then
        return
    end
    local _, destination_host = jid.split(destination)
    if not destination_host or not gateway_host_set[destination_host:lower()] then
        return
    end

    local pubsub = request:get_child("pubsub", pubsub_ns)
    local items = pubsub and pubsub:get_child("items", pubsub_ns)
    local node = items and items.attr.node
    if node ~= data_ns and node ~= metadata_ns then
        return
    end

    local bare_destination = jid.bare(destination)
    local avatar_owner = contact_jid_for(destination)
    if avatar_owner ~= destination then
        module:log("info", "Resolved MUC avatar request %s to gateway contact %s", destination, avatar_owner)
    end

    local custom = static_avatar("custom", avatar_owner)
    if not custom then
        if avatar_owner == destination then
            module:log("debug", "No custom avatar mapped for gateway JID %s", destination)
        else
            module:log("debug", "No custom avatar for MUC occupant %s mapped to %s", destination, avatar_owner)
        end
        return
    end

    local requested_id
    for item in items:childtags("item", pubsub_ns) do
        requested_id = item.attr.id
        if requested_id then
            break
        end
    end
    module:log("info", "Serving custom avatar %s for %s (owner=%s, node=%s, requested-id=%s, avatar-id=%s)",
        custom.path, bare_destination, avatar_owner, node, requested_id or "latest", custom.id)
    -- Clients can have cached the gateway's previous metadata and ask for its
    -- old item ID. Return the custom bytes using that requested ID so retrieval
    -- succeeds even before the client refreshes metadata.
    avatar_reply(request, custom, node, origin, node == data_ns and requested_id or nil)
    if node == data_ns and requested_id and requested_id ~= custom.id then
        send_avatar_metadata_notification(bare_destination, origin.full_jid, custom, origin)
    end
    return true
end

local function handle_vcard_iq(event)
    local request = event.stanza
    local origin = event.origin
    if request.attr.type ~= "get" or not origin or origin.type ~= "c2s" or not request.attr.to then
        return
    end
    local query = request:get_child("vCard", vcard_ns)
    if not query then
        return
    end
    local _, destination_host = jid.split(request.attr.to)
    if not destination_host or not gateway_host_set[destination_host:lower()] then
        return
    end

    local avatar_owner = contact_jid_for(request.attr.to)
    if avatar_owner ~= request.attr.to then
        module:log("info", "Resolved MUC vCard request %s to gateway contact %s", request.attr.to, avatar_owner)
    end
    local custom = static_avatar("custom", avatar_owner)
    if not custom then
        return
    end

    local response = st.reply(request)
    response:tag("vCard", { xmlns = vcard_ns })
        :tag("PHOTO")
            :tag("TYPE"):text(custom.content_type):up()
            :tag("BINVAL"):text(custom.encoded):up():up():up()
    origin.send(response)
    module:log("info", "Serving custom vCard photo %s for %s (owner=%s)",
        custom.path, jid.bare(request.attr.to), avatar_owner)
    return true
end

module:hook("pre-iq/bare", handle_avatar_iq, 100)
module:hook("pre-iq/full", handle_avatar_iq, 100)
module:hook("pre-iq/bare", handle_vcard_iq, 100)
module:hook("pre-iq/full", handle_vcard_iq, 100)
module:hook("message/bare", rewrite_avatar_notification, 100)
module:hook("message/full", rewrite_avatar_notification, 100)
module:hook("presence/bare", handle_muc_presence, 100)
module:hook("presence/full", handle_muc_presence, 100)
module:hook("presence/host", handle_muc_presence, 100)
module:hook("presence/initial", refresh_roster_avatar_metadata)
