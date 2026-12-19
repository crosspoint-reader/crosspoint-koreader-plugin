local DataStorage = require("datastorage")
local JSON = require("json")
local SQ3 = require("lua-ljsqlite3/init")
local lfs = require("libs/libkoreader-lfs")
local md5 = require("ffi/sha2").md5
local plugin_dir = debug.getinfo(1, "S").source:sub(2):match("^(.*)/")
local Sync = dofile(plugin_dir .. "/sync.lua")
local Transport = dofile(plugin_dir .. "/transport.lua")
local Annotations = dofile(plugin_dir .. "/annotations.lua")

-- This function runs only in a child process; it never accesses UI or reader objects.
return function(settings, sent, annotation_sent, snapshot, automatic, checkpoint, all_annotations, current)
    local conn, looper, ok_result, error_result
    local synced = 0
    local skipped, failed, annotation_skipped = {}, {}, {}
    local annotation_books, annotation_updates, progress = 0, 0, 0
    -- Each checkpoint also shows the parent that uploads are still being acknowledged.
    local function acknowledged()
        progress = progress + 1
        checkpoint({ ok = false, result = "Sync interrupted. Retry after the next Progress sync.",
            sent = sent, annotation_sent = annotation_sent, progress = progress })
    end
    local ok, err = pcall(function()
        TURBO_SSL = true
        __TURBO_USE_LUASOCKET__ = true
        local turbo = require("turbo")
        Transport.install(turbo)
        looper = turbo.ioloop.IOLoop()
        looper:add_callback(function()
            local uploaded, upload_error = pcall(function()
                local client = turbo.async.HTTPClient({ verify_ca = true, ca_path = plugin_dir .. "/cacert.pem" }, looper, 4 * 1024 * 1024)
                local function uploadAnnotations(snapshot, keep_missing)
                    local previous = annotation_sent[snapshot.document] or {}
                    annotation_sent[snapshot.document] = previous
                    for _, kind in ipairs({ "clippings", "bookmarks" }) do
                        local changes, next_state = Annotations.changes(snapshot[kind], previous[kind] or {}, JSON.encode, md5, not automatic and not all_annotations, keep_missing)
                        for first = 1, #changes, 50 do
                            local batch = {}
                            for i = first, math.min(first + 49, #changes) do batch[#batch + 1] = changes[i] end
                            local response = coroutine.yield(client:fetch(settings.server .. "/api/v1/" .. kind .. "/" .. snapshot.document, {
                                method = "PUT", body = JSON.encode({ items = batch }),
                                connect_timeout = 10, request_timeout = 30, allow_redirects = false,
                                on_headers = function(headers)
                                    headers:add("Content-Type", "application/json")
                                    headers:add("x-auth-user", settings.username)
                                    headers:add("x-auth-key", settings.userkey)
                                end,
                            }))
                            local decoded, result = pcall(JSON.decode, response.body or "")
                            if response.error then error(Sync.connectionError(response), 0) end
                            if response.code ~= 200 or not decoded or type(result) ~= "table" or result.accepted ~= #batch then
                                error("Could not sync " .. kind .. ". Check your account, server version and connection, then retry.", 0)
                            end
                            previous[kind] = previous[kind] or {}
                            for _, item in ipairs(batch) do previous[kind][item.id] = next_state[item.id] end
                            annotation_updates = annotation_updates + #batch
                            acknowledged()
                        end
                    end
                    annotation_books = annotation_books + 1
                end
                if snapshot then uploadAnnotations(snapshot, all_annotations) end
                if all_annotations then
                    dofile(plugin_dir .. "/library_annotations.lua").each(snapshot, md5, uploadAnnotations, annotation_skipped)
                    return
                end
                local path = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
                if not lfs.attributes(path, "mode") then
                    if snapshot then return end
                    error("No statistics database. Enable KOReader Reading statistics and read a book first.", 0)
                end
                conn = SQ3.open(path)
                conn:exec("PRAGMA query_only=ON;")
                local books = Sync.books(conn)
                conn:close()
                conn = nil
                -- Automatic syncs read only the open book's status; a full sync reads every sidecar.
                local summaries, all_known = {}, false
                if not automatic then
                    local scanned, found = pcall(function() return dofile(plugin_dir .. "/library_annotations.lua").summaries(Sync.summary) end)
                    if scanned then summaries, all_known = found, true end
                end
                if current then summaries[current.document] = current.summary end
                if #books == 0 then
                    if automatic or snapshot then return end
                    error("No recorded reading history to sync.", 0)
                end
                -- Sends one book's history, batch by batch. Returns false for an import conflict.
                local function sendHistory(book, payload)
                    for _, batch in ipairs(Sync.batches(payload, Sync.HISTORY_BATCH)) do
                        local response = coroutine.yield(client:fetch(settings.server .. "/api/v1/stats/koreader", {
                            method = "POST", body = JSON.encode(batch),
                            connect_timeout = 10, request_timeout = Sync.HISTORY_TIMEOUT, allow_redirects = false,
                            on_headers = function(headers)
                                headers:add("Content-Type", "application/json")
                                headers:add("x-auth-user", settings.username)
                                headers:add("x-auth-key", settings.userkey)
                            end,
                        }))
                        if response.error then error(Sync.connectionError(response), 0) end
                        local decoded, result = pcall(JSON.decode, response.body or "")
                        -- Preserve legacy totals; one conflicting book must not block the library.
                        if response.code == 409 then return false end
                        if response.code ~= 200 then
                            local detail = decoded and type(result) == "table" and type(result.message) == "string" and result.message:sub(1, 500)
                            error(detail or ("Server returned HTTP " .. tostring(response.code) .. ". Check your account and server version."), 0)
                        end
                        if not decoded or not Sync.acknowledged(result, batch) then error("Server did not acknowledge the history. Update CrossPoint Sync and retry.", 0) end
                        acknowledged()
                    end
                    return true
                end
                local in_a_row = 0
                for _, book in ipairs(books) do
                    conn = SQ3.open(path)
                    conn:exec("PRAGMA query_only=ON;")
                    -- shortcut: read whole books to detect changes; read only new records if large libraries make this slow.
                    local read, payload = pcall(Sync.payload, conn, book, settings.timezone)
                    conn:close()
                    conn = nil
                    local sent_ok, outcome = true, nil
                    if not read then
                        sent_ok, outcome = false, payload
                    elseif #payload.pages == 0 then
                        sent_ok, outcome = false, "Reading history changed during sync. Retry Sync now."
                    else
                        local fingerprint = Sync.fingerprint(md5(JSON.encode(payload)), summaries[book.md5], sent[book.md5], all_known)
                        payload.summary = summaries[book.md5]
                        if not automatic or sent[book.md5] ~= fingerprint then
                            sent_ok, outcome = pcall(sendHistory, book, payload)
                            if sent_ok and outcome then
                                sent[book.md5] = fingerprint
                                synced = synced + 1
                                acknowledged()
                            elseif sent_ok then
                                skipped[#skipped + 1] = book.title
                            end
                        end
                    end
                    if sent_ok then
                        in_a_row = 0
                    else
                        -- One book that fails doesn't stop the others; several in a row means every book would.
                        failed[#failed + 1] = book.title .. ": " .. tostring(outcome)
                        in_a_row = in_a_row + 1
                        if in_a_row >= Sync.FAILURES_IN_A_ROW then
                            error(tostring(in_a_row) .. " books in a row could not sync, so later books were not tried.", 0)
                        end
                    end
                end
            end)
            looper:close()
            ok_result, error_result = uploaded, upload_error
        end)
        looper:start()
    end)
    if conn then pcall(function() conn:close() end) end
    if looper then pcall(function() looper:close() end) end
    if ok then ok, err = ok_result, error_result end
    local retry = "Your history is still on this reader. Retry Sync now; already received records will not be counted twice."
    local result = ok and (all_annotations and "Annotation backfill complete." or (tostring(synced) .. " books of history synced to CrossPoint."))
        or (tostring(synced) .. " books synced before stopping.\n\n" .. tostring(err or "Upload worker stopped unexpectedly.") .. "\n\n" .. retry)
    if #failed > 0 then
        result = result .. "\n\nCould not sync history for " .. tostring(#failed) .. " books:\n" .. table.concat(failed, "\n")
        if ok then result = result .. "\n\n" .. retry end
    end
    if not ok and all_annotations then
        result = "Annotation backfill stopped.\n\n" .. tostring(err or "Upload worker stopped unexpectedly.")
            .. "\n\nReader data is unchanged. Run Sync all highlights and bookmarks again; acknowledged batches will not be resent."
    end
    if #skipped > 0 then
        result = result .. "\n\nSkipped history for " .. tostring(#skipped) .. " books with existing import conflicts: " .. table.concat(skipped, "; ") .. ". Their saved history is unchanged."
    end
    result = result .. "\n\nAnnotation books checked: " .. annotation_books .. "; acknowledged changes: " .. annotation_updates .. "."
    if not all_annotations then result = result .. " Only the open book is checked for annotations; use Sync all highlights and bookmarks for saved books." end
    if #annotation_skipped > 0 then
        result = result .. "\n\nSkipped annotation books (saved data unchanged):\n" .. table.concat(annotation_skipped, "\n")
    end
    local ok_all = ok == true and #failed == 0
    return { ok = ok_all, complete = ok_all and synced > 0 and #skipped == 0, result = result, sent = sent, annotation_sent = annotation_sent }
end
