Bridge.Database.AfterMigration("sky_phone", function()
local function uuid()
    local rows = Bridge.Database.Query("SELECT UUID() AS `id`", {})
    local value = rows[1] and rows[1].id
    if type(value) ~= "string" then error("[sky_phone] Could not generate a DarkChat E2E UUID.") end
    return value
end

local function identifier(source)
    local session, error_response = SkyPhone.RequireSession(source)
    if not session then return nil, error_response end
    local value = Bridge.Framework.GetIdentifier(source)
    if type(value) ~= "string" or value == "" or #value > 80 then
        return nil, { success = false, error = "player_unavailable" }
    end
    return value
end

local function valid_uuid(value)
    return type(value) == "string" and #value == 36
        and value:match("^[0-9a-fA-F]+%-[0-9a-fA-F]+%-[0-9a-fA-F]+%-[0-9a-fA-F]+%-[0-9a-fA-F]+$") ~= nil
end

local function valid_b64(value, minimum, maximum)
    return type(value) == "string" and #value >= minimum and #value <= maximum
        and value:match("^[A-Za-z0-9+/]+=*$") ~= nil
end

local function is_rate_limited(source, operation, maximum)
    return not SkyPhone.AllowOperation(source, "darkchat_e2e_" .. operation, maximum, 60)
end

local function public_alias(author_identifier)
    -- Prefer the alias the author last chose on Deepweb, so a line opened from a
    -- public transmission is labelled the way both players saw it. Fall back to
    -- the pseudonym when the author posted anonymously.
    local rows = Bridge.Database.Query([[
        SELECT `author_pseudonym`, `nickname` FROM `sky_phone_deepweb_posts`
        WHERE `author_identifier` = ? AND `status` = 'visible'
        ORDER BY `created_at` DESC LIMIT 1
    ]], { author_identifier })
    local row = rows[1]
    if not row then return "dc_unlinked" end
    local nickname = type(row.nickname) == "string" and row.nickname:match("^%s*(.-)%s*$") or ""
    if nickname ~= "" and nickname ~= "Anonymous" and #nickname <= 32 then return nickname end
    return row.author_pseudonym or "dc_unlinked"
end

Bridge.Callbacks.Register("sky_phone:darkchat-e2e:key-register", function(source, data)
    if is_rate_limited(source, "key_register", 10) then return { success = false, error = "rate_limited" } end
    local owner, error_response = identifier(source)
    if not owner then return error_response end
    if type(data) ~= "table" or not valid_b64(data.publicKey, 80, 100)
        or type(data.fingerprint) ~= "string" or not data.fingerprint:match("^[0-9a-fA-F][0-9a-fA-F]+$")
        or #data.fingerprint ~= 16 then
        return { success = false, error = "invalid_public_key" }
    end
    Bridge.Database.Query([[
        INSERT INTO `sky_phone_darkchat_e2e_keys` (`owner_identifier`, `public_key`, `fingerprint`)
        VALUES (?, ?, ?)
        ON DUPLICATE KEY UPDATE `public_key` = VALUES(`public_key`), `fingerprint` = VALUES(`fingerprint`)
    ]], { owner, data.publicKey, data.fingerprint:lower() })
    return { success = true, data = { fingerprint = data.fingerprint:lower() } }
end)

Bridge.Callbacks.Register("sky_phone:darkchat-e2e:invite", function(source, data)
    if is_rate_limited(source, "invite", 10) then return { success = false, error = "rate_limited" } end
    local requester, error_response = identifier(source)
    if not requester then return error_response end
    if type(data) ~= "table" or not valid_uuid(data.postId) then
        return { success = false, error = "invalid_request" }
    end
    local post_rows = Bridge.Database.Query([[
        SELECT `author_identifier`, `author_pseudonym`
        FROM `sky_phone_deepweb_posts` WHERE `id` = ? AND `status` = 'visible' LIMIT 1
    ]], { data.postId })
    local post = post_rows[1]
    if not post then return { success = false, error = "post_not_found" } end
    local recipient = post.author_identifier
    if recipient == requester then return { success = false, error = "self_contact" } end
    local keys = Bridge.Database.Query([[
        SELECT `owner_identifier`, `public_key` FROM `sky_phone_darkchat_e2e_keys`
        WHERE `owner_identifier` IN (?, ?)
    ]], { requester, recipient })
    local requester_key, recipient_key
    for _, row in ipairs(keys) do
        if row.owner_identifier == requester then requester_key = row.public_key end
        if row.owner_identifier == recipient then recipient_key = row.public_key end
    end
    if not requester_key then return { success = false, error = "register_key_first" } end
    if not recipient_key then return { success = false, error = "recipient_not_on_darkchat" } end
    local invite_id = uuid()
    Bridge.Database.Query([[
        INSERT INTO `sky_phone_darkchat_e2e_invites`
            (`id`, `requester_identifier`, `recipient_identifier`, `status`)
        VALUES (?, ?, ?, 'pending')
        ON DUPLICATE KEY UPDATE `status` = IF(`status` = 'declined', 'pending', `status`),
            `updated_at` = CURRENT_TIMESTAMP
    ]], { invite_id, requester, recipient })
    local existing = Bridge.Database.Query([[
        SELECT `id`, `status` FROM `sky_phone_darkchat_e2e_invites`
        WHERE `requester_identifier` = ? AND `recipient_identifier` = ? LIMIT 1
    ]], { requester, recipient })
    local row = existing[1]
    if not row then return { success = false, error = "request_failed" } end
    return { success = true, data = {
        inviteId = row.id,
        status = row.status,
        peerAlias = public_alias(recipient),
        peerPublicKey = recipient_key,
    } }
end)

Bridge.Callbacks.Register("sky_phone:darkchat-e2e:requests", function(source)
    if is_rate_limited(source, "requests", 30) then return { success = false, error = "rate_limited" } end
    local recipient, error_response = identifier(source)
    if not recipient then return error_response end
    local rows = Bridge.Database.Query([[
        SELECT invite.`id`, invite.`created_at`, keyring.`public_key`
        FROM `sky_phone_darkchat_e2e_invites` invite
        JOIN `sky_phone_darkchat_e2e_keys` keyring ON keyring.`owner_identifier` = invite.`requester_identifier`
        WHERE invite.`recipient_identifier` = ? AND invite.`status` = 'pending'
        ORDER BY invite.`created_at` DESC LIMIT 50
    ]], { recipient })
    local requests = {}
    for _, row in ipairs(rows) do
        requests[#requests + 1] = {
            inviteId = row.id,
            createdAt = tostring(row.created_at),
            peerAlias = public_alias((function()
                local ids = Bridge.Database.Query([[
                    SELECT `requester_identifier` FROM `sky_phone_darkchat_e2e_invites` WHERE `id` = ? LIMIT 1
                ]], { row.id })
                return ids[1] and ids[1].requester_identifier
            end)()),
            peerPublicKey = row.public_key,
        }
    end
    return { success = true, data = { requests = requests } }
end)

Bridge.Callbacks.Register("sky_phone:darkchat-e2e:respond", function(source, data)
    if is_rate_limited(source, "respond", 20) then return { success = false, error = "rate_limited" } end
    local recipient, error_response = identifier(source)
    if not recipient then return error_response end
    if type(data) ~= "table" or not valid_uuid(data.inviteId)
        or (data.accept ~= true and data.accept ~= false) then
        return { success = false, error = "invalid_request" }
    end
    local rows = Bridge.Database.Query([[
        SELECT invite.`requester_identifier`, keyring.`public_key`
        FROM `sky_phone_darkchat_e2e_invites` invite
        JOIN `sky_phone_darkchat_e2e_keys` keyring ON keyring.`owner_identifier` = invite.`requester_identifier`
        WHERE invite.`id` = ? AND invite.`recipient_identifier` = ? AND invite.`status` = 'pending' LIMIT 1
    ]], { data.inviteId, recipient })
    local invite = rows[1]
    if not invite then return { success = false, error = "request_not_found" } end
    if data.accept then
        local own_keys = Bridge.Database.Query("SELECT `public_key` FROM `sky_phone_darkchat_e2e_keys` WHERE `owner_identifier` = ? LIMIT 1", { recipient })
        if not own_keys[1] then return { success = false, error = "register_key_first" } end
    end
    local status = data.accept and "accepted" or "declined"
    Bridge.Database.Query([[
        UPDATE `sky_phone_darkchat_e2e_invites` SET `status` = ?
        WHERE `id` = ? AND `recipient_identifier` = ? AND `status` = 'pending'
    ]], { status, data.inviteId, recipient })
    return { success = true, data = {
        inviteId = data.inviteId,
        status = status,
        peerAlias = public_alias(invite.requester_identifier),
        peerPublicKey = invite.public_key,
    } }
end)

Bridge.Callbacks.Register("sky_phone:darkchat-e2e:contacts", function(source)
    if is_rate_limited(source, "contacts", 30) then return { success = false, error = "rate_limited" } end
    local owner, error_response = identifier(source)
    if not owner then return error_response end
    local rows = Bridge.Database.Query([[
        SELECT invite.`id`, invite.`requester_identifier`, invite.`recipient_identifier`, keyring.`public_key`
        FROM `sky_phone_darkchat_e2e_invites` invite
        JOIN `sky_phone_darkchat_e2e_keys` keyring
            ON keyring.`owner_identifier` = IF(invite.`requester_identifier` = ?, invite.`recipient_identifier`, invite.`requester_identifier`)
        WHERE (invite.`requester_identifier` = ? OR invite.`recipient_identifier` = ?)
            AND invite.`status` = 'accepted'
        ORDER BY invite.`updated_at` DESC LIMIT 100
    ]], { owner, owner, owner })
    local contacts = {}
    for _, row in ipairs(rows) do
        local peer = row.requester_identifier == owner and row.recipient_identifier or row.requester_identifier
        contacts[#contacts + 1] = {
            inviteId = row.id,
            peerAlias = public_alias(peer),
            peerPublicKey = row.public_key,
        }
    end
    return { success = true, data = { contacts = contacts } }
end)

local function accepted_invite(invite_id, owner)
    local rows = Bridge.Database.Query([[
        SELECT `id` FROM `sky_phone_darkchat_e2e_invites`
        WHERE `id` = ? AND (`requester_identifier` = ? OR `recipient_identifier` = ?)
            AND `status` = 'accepted' LIMIT 1
    ]], { invite_id, owner, owner })
    return rows[1] ~= nil
end

Bridge.Callbacks.Register("sky_phone:darkchat-e2e:messages", function(source, data)
    if is_rate_limited(source, "messages", 60) then return { success = false, error = "rate_limited" } end
    local owner, error_response = identifier(source)
    if not owner then return error_response end
    if type(data) ~= "table" or not valid_uuid(data.inviteId)
        or not accepted_invite(data.inviteId, owner) then
        return { success = false, error = "conversation_not_found" }
    end
    local rows = Bridge.Database.Query([[
        SELECT `id`, `sender_identifier`, `iv`, `ciphertext`, `created_at`
        FROM `sky_phone_darkchat_e2e_messages`
        WHERE `invite_id` = ? ORDER BY `created_at` DESC, `id` DESC LIMIT 100
    ]], { data.inviteId })
    local messages = {}
    for _, row in ipairs(rows) do
        messages[#messages + 1] = {
            id = row.id,
            mine = row.sender_identifier == owner,
            iv = row.iv,
            ciphertext = row.ciphertext,
            createdAt = tostring(row.created_at),
        }
    end
    return { success = true, data = { messages = messages } }
end)

Bridge.Callbacks.Register("sky_phone:darkchat-e2e:send", function(source, data)
    if is_rate_limited(source, "send", 40) then return { success = false, error = "rate_limited" } end
    local owner, error_response = identifier(source)
    if not owner then return error_response end
    if type(data) ~= "table" or not valid_uuid(data.inviteId)
        or not accepted_invite(data.inviteId, owner)
        or type(data.iv) ~= "string" or #data.iv ~= 16 or not valid_b64(data.iv, 16, 16)
        or not valid_b64(data.ciphertext, 24, 12000) then
        return { success = false, error = "invalid_encrypted_message" }
    end
    local id = uuid()
    local result = Bridge.Database.Query([[
        INSERT INTO `sky_phone_darkchat_e2e_messages`
            (`id`, `invite_id`, `sender_identifier`, `iv`, `ciphertext`)
        VALUES (?, ?, ?, ?, ?)
    ]], { id, data.inviteId, owner, data.iv, data.ciphertext })
    local count = type(result) == "number" and result or (type(result) == "table" and tonumber(result.affectedRows) or 0)
    if count ~= 1 then return { success = false, error = "request_failed" } end
    return { success = true, data = { id = id } }
end)
end)
