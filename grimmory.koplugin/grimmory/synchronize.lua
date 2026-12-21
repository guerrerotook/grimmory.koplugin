local ReadCollection = require("readcollection")
local md5 = require("ffi/MD5")
local ffiutil = require("ffi/util")
local util = require("util")

local BookType = require("grimmory/book_type")
local GrimmoryLogger = require("grimmory/logger")

local logger = GrimmoryLogger:new()

-- A request that failed without a HTTP status may still have been
-- delivered (for example a timeout while reading the response).
---@param code number | nil
---@return boolean
local function is_ambiguous_failure(code)
    return code == nil or code == 0
end

---@param book GrimmoryLocalBook
---@return boolean
local function is_current_local_book(book)
    return util.fileExists(book.book_path) and util.partialMD5(book.book_path) == book.book_md5
end

---@param filename string | nil
---@return string | nil
local function file_extension(filename)
    if type(filename) ~= "string" then
        return nil
    end

    local extension = util.getFileNameSuffix(filename)
    if type(extension) ~= "string" or extension == "" then
        return nil
    end

    return extension:lower()
end

---@param path string
---@return string
local function canonical_path(path)
    return ffiutil.realpath(path) or path
end

---@param path string
---@param directory string
---@return boolean
local function is_within_directory(path, directory)
    path = canonical_path(path)
    directory = canonical_path(directory):gsub("/+$", "")

    return path == directory or path:sub(1, #directory + 1) == directory .. "/"
end

---@param local_identifiers table
---@param remote_book Book
---@return boolean
local function identifiers_match(local_identifiers, remote_book)
    local metadata = remote_book.metadata or {}
    local function first_identifier(keys)
        for _, key in ipairs(keys) do
            local value = local_identifiers[key]
            if value ~= nil and value ~= "" then
                return tostring(value)
            end
        end
    end

    local isbn = first_identifier({
        "isbn13", "urn:isbn13", "isbn10", "isbn", "urn:isbn",
    })
    local asin = first_identifier({ "amazon", "urn:amazon", "mobi-asin" })

    return
        isbn ~= nil
        and (isbn == tostring(metadata.isbn10) or isbn == tostring(metadata.isbn13))
        or asin ~= nil and asin == tostring(metadata.asin)
end

local function has_matchable_identifier(identifiers)
    for _, key in ipairs({
        "isbn13", "urn:isbn13", "isbn10", "isbn", "urn:isbn",
        "amazon", "urn:amazon", "mobi-asin",
    }) do
        local value = identifiers[key]
        if value ~= nil and value ~= "" then
            return true
        end
    end

    return false
end

---@class GrimmorySynchronize
---@field repository GrimmoryLocalRepository
---@field reading_annotations GrimmoryReadingAnnotations
---@field reading_progress_manager ReadingProgressManager
---@field settings GrimmorySettings
---@field api GrimmoryAPI
---@field doc_metadata GrimmoryDocMetadata
---@field upload GrimmoryUpload | nil
local GrimmorySynchronize = {}

function GrimmorySynchronize:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    o.book_properties_cache = o.book_properties_cache or {}
    return o
end

-- The API catalog currently has no trustworthy file hash. Keep these links
-- session-only until the server can prove that a local file matches its book.
function GrimmorySynchronize:markSessionOnlyBook(book_id, book_path, book_md5)
    if not self.settings or not self.settings.data or book_id == nil then
        return false
    end

    local links = self.settings.data.session_only_links or {}
    links[tostring(book_id)] = {
        book_path = book_path and canonical_path(book_path) or nil,
        book_md5 = book_md5,
    }
    self.settings.data.session_only_links = links
    if book_path ~= nil and book_md5 ~= nil then
        local paths = self.settings.data.session_only_paths or {}
        local resolved_path = canonical_path(book_path)
        paths[resolved_path .. "\n" .. book_md5] = {
            book_path = resolved_path,
            book_md5 = book_md5,
        }
        self.settings.data.session_only_paths = paths
    end

    if type(self.settings.write) ~= "function" then
        return false
    end

    return self.settings:write() == true
end

function GrimmorySynchronize:markSessionOnlyPath(book_path, book_md5, grimmory_id)
    if not self.settings or not self.settings.data or type(book_path) ~= "string" then
        return false
    end

    book_path = canonical_path(book_path)
    book_md5 = book_md5 or (util.fileExists(book_path) and util.partialMD5(book_path))
    if type(book_md5) ~= "string" or book_md5 == "" then
        return false
    end

    local paths = self.settings.data.session_only_paths or {}
    paths[book_path .. "\n" .. book_md5] = {
        book_path = book_path,
        book_md5 = book_md5,
        grimmory_id = grimmory_id,
    }
    self.settings.data.session_only_paths = paths

    if type(self.settings.write) ~= "function" then
        return false
    end

    return self.settings:write() == true
end

function GrimmorySynchronize:markNewlyVerifiedPath(book_path, book_md5, grimmory_id)
    if not self.settings or not self.settings.data or type(book_path) ~= "string" then
        return false
    end

    book_path = canonical_path(book_path)
    book_md5 = book_md5 or (util.fileExists(book_path) and util.partialMD5(book_path))
    if type(book_md5) ~= "string" or book_md5 == "" or grimmory_id == nil then
        return false
    end

    local paths = self.settings.data.newly_verified_paths or {}
    paths[book_path .. "\n" .. book_md5] = {
        book_path = book_path,
        book_md5 = book_md5,
        grimmory_id = grimmory_id,
    }
    self.settings.data.newly_verified_paths = paths
    if type(self.settings.write) ~= "function" then
        return false
    end

    return self.settings:write() == true
end

function GrimmorySynchronize:markNewlyVerifiedBook(book_id, book_path, book_md5, grimmory_id)
    if not self.settings or not self.settings.data or book_id == nil then
        return false
    end

    local data = self.settings.data
    local key = tostring(book_id)
    local verified_links = data.newly_verified_links or {}
    local previous_verified_link = verified_links[key]
    local session_links = data.session_only_links or {}
    local session_paths = data.session_only_paths or {}
    local removed_session_links = {}
    local removed_session_paths = {}
    local resolved_path = book_path and canonical_path(book_path) or nil

    if resolved_path ~= nil then
        local session_link = session_links[key]
        if session_link ~= nil
            and session_link.book_path ~= nil
            and canonical_path(session_link.book_path) == resolved_path
        then
            removed_session_links[key] = session_link
            session_links[key] = nil
        end

        for path_key, session_path in pairs(session_paths) do
            if session_path.book_path ~= nil
                and canonical_path(session_path.book_path) == resolved_path
            then
                removed_session_paths[path_key] = session_path
                session_paths[path_key] = nil
            end
        end
    end

    verified_links[key] = {
        book_path = book_path and canonical_path(book_path) or nil,
        book_md5 = book_md5,
        grimmory_id = grimmory_id,
    }
    data.newly_verified_links = verified_links
    data.session_only_links = session_links
    data.session_only_paths = session_paths

    if type(self.settings.write) == "function" and self.settings:write() == true then
        return true
    end

    if previous_verified_link ~= nil then
        verified_links[key] = previous_verified_link
    else
        verified_links[key] = nil
    end
    for session_key, session_link in pairs(removed_session_links) do
        session_links[session_key] = session_link
    end
    for path_key, session_path in pairs(removed_session_paths) do
        session_paths[path_key] = session_path
    end
    return false
end

function GrimmorySynchronize:clearSessionOnlyMarkersForVerifiedBook(book_id, book_path)
    local data = self.settings and self.settings.data
    if data == nil
        or book_id == nil
        or type(book_path) ~= "string"
        or type(self.settings.write) ~= "function"
    then
        return false
    end

    local resolved_path = canonical_path(book_path)
    local key = tostring(book_id)
    local session_links = data.session_only_links or {}
    local session_paths = data.session_only_paths or {}
    local removed_session_link = nil
    local removed_session_paths = {}

    local session_link = session_links[key]
    if session_link ~= nil
        and session_link.book_path ~= nil
        and canonical_path(session_link.book_path) == resolved_path
    then
        removed_session_link = session_link
        session_links[key] = nil
    end

    for path_key, session_path in pairs(session_paths) do
        if session_path.book_path ~= nil
            and canonical_path(session_path.book_path) == resolved_path
        then
            removed_session_paths[path_key] = session_path
            session_paths[path_key] = nil
        end
    end

    if removed_session_link == nil and next(removed_session_paths) == nil then
        return true
    end

    data.session_only_links = session_links
    data.session_only_paths = session_paths
    if self.settings:write() == true then
        return true
    end

    if removed_session_link ~= nil then
        session_links[key] = removed_session_link
    end
    for path_key, session_path in pairs(removed_session_paths) do
        session_paths[path_key] = session_path
    end
    return false
end

function GrimmorySynchronize:isNewlyVerifiedBook(book_id, book_path, grimmory_id)
    local data = self.settings and self.settings.data
    if data == nil then
        return false
    end

    local links = data.newly_verified_links or {}
    local link = book_id ~= nil and links[tostring(book_id)] or nil
    if link ~= nil
        and (grimmory_id == nil or tostring(link.grimmory_id) == tostring(grimmory_id))
        and (
            book_path == nil
            or link.book_path == nil
            or canonical_path(link.book_path) == canonical_path(book_path)
        )
    then
        return true
    end

    if book_path ~= nil then
        local resolved_path = canonical_path(book_path)
        local current_md5 = util.fileExists(resolved_path) and util.partialMD5(resolved_path) or nil
        for _, candidate in pairs(data.newly_verified_paths or {}) do
            if candidate.book_path ~= nil
                and canonical_path(candidate.book_path) == resolved_path
                and (current_md5 == nil or candidate.book_md5 == current_md5)
                and (grimmory_id == nil or tostring(candidate.grimmory_id) == tostring(grimmory_id))
            then
                return true
            end
        end
    end

    return false
end

function GrimmorySynchronize:clearNewlyVerifiedBook(book_id, book_path)
    local data = self.settings and self.settings.data
    if data == nil or type(self.settings.write) ~= "function" then
        return false
    end

    local links = data.newly_verified_links or {}
    local paths = data.newly_verified_paths or {}
    local previous_link = book_id ~= nil and links[tostring(book_id)] or nil
    local path_key = nil
    local previous_path = nil
    if book_path ~= nil and util.fileExists(book_path) then
        path_key = canonical_path(book_path) .. "\n" .. util.partialMD5(book_path)
        previous_path = paths[path_key]
    end

    if book_id ~= nil then
        links[tostring(book_id)] = nil
    end
    if path_key ~= nil then
        paths[path_key] = nil
    end
    data.newly_verified_links = links
    data.newly_verified_paths = paths

    if self.settings:write() then
        return true
    end

    if previous_link ~= nil then
        links[tostring(book_id)] = previous_link
    end
    if path_key ~= nil and previous_path ~= nil then
        paths[path_key] = previous_path
    end
    return false
end

---@param book_id integer | nil
---@param book_path string | nil
---@return boolean
function GrimmorySynchronize:isSessionOnlyLink(book_id, book_path)
    local data = self.settings and self.settings.data
    local links = data and data.session_only_links
    if book_id ~= nil and links ~= nil and links[tostring(book_id)] ~= nil then
        return true
    end

    if book_path ~= nil then
        local resolved_path = canonical_path(book_path)
        if links ~= nil then
            for _, link in pairs(links) do
                if link.book_path ~= nil and canonical_path(link.book_path) == resolved_path then
                    return true
                end
            end
        end

        local paths = data and data.session_only_paths
        if paths ~= nil then
            for _, link in pairs(paths) do
                if link.book_path ~= nil and canonical_path(link.book_path) == resolved_path then
                    return true
                end
            end
        end
    end

    return false
end

function GrimmorySynchronize:markManagedDownload(
    book_path,
    grimmory_id,
    expected_partial_md5,
    expected_full_md5,
    is_batch_download
)
    if not self.settings or not self.settings.data or not util.fileExists(book_path) then
        return false
    end

    local book_md5 = expected_partial_md5 or util.partialMD5(book_path)
    if type(book_md5) ~= "string" or book_md5 == "" then
        logger:warn("Cannot record managed ownership without a file hash:", book_path)
        return false
    end
    local full_md5 = expected_full_md5 or md5.sumFile(book_path)
    if type(full_md5) ~= "string" or full_md5 == "" then
        logger:warn("Cannot record managed ownership without a full file hash:", book_path)
        return false
    end

    local downloads = self.settings.data.managed_downloads or {}
    book_path = canonical_path(book_path)
    local was_batch_download = downloads[book_path]
        and downloads[book_path].batch_download == true
        and self:isVerifiedBookLink(book_path, grimmory_id)
    downloads[book_path] = {
        book_md5 = book_md5,
        grimmory_id = grimmory_id,
        full_md5 = full_md5,
        batch_download = is_batch_download == true or was_batch_download == true,
    }
    self.settings.data.managed_downloads = downloads

    if type(self.settings.write) ~= "function" then
        return false
    end

    return self.settings:write() == true
end

---@param book_path string
---@param grimmory_id number | nil
---@return boolean
function GrimmorySynchronize:isVerifiedBookLink(book_path, grimmory_id)
    local data = self.settings and self.settings.data
    local downloads = data and data.managed_downloads
    book_path = canonical_path(book_path)
    local owned = downloads and downloads[book_path]

    return
        owned ~= nil
        and grimmory_id ~= nil
        and tostring(owned.grimmory_id) == tostring(grimmory_id)
        and util.fileExists(book_path)
        and util.partialMD5(book_path) == owned.book_md5
        and type(owned.full_md5) == "string"
        and md5.sumFile(book_path) == owned.full_md5
end

---@param book_path string
---@return boolean
function GrimmorySynchronize:isManagedDownload(book_path)
    local data = self.settings and self.settings.data
    local downloads = data and data.managed_downloads
    book_path = canonical_path(book_path)
    local owned = downloads and downloads[book_path]

    if owned == nil then
        return false
    end

    if not util.fileExists(book_path)
        or util.partialMD5(book_path) ~= owned.book_md5
        or type(owned.full_md5) ~= "string"
        or md5.sumFile(book_path) ~= owned.full_md5
    then
        downloads[book_path] = nil
        if self.settings.write then
            self.settings:write()
        end
        return false
    end

    return true
end

---@param book_path string
---@return boolean
function GrimmorySynchronize:isBatchManagedDownload(book_path)
    local data = self.settings and self.settings.data
    local downloads = data and data.managed_downloads
    local owned = downloads and downloads[canonical_path(book_path)]

    return owned ~= nil and owned.batch_download == true
end

---@param book_id integer
---@param callback function
function GrimmorySynchronize:pushBookProgress(book_id, callback)
    if not self.settings:getSyncReadingProgress() then
        logger:info("Reading progress skipped because feature is disabled for:", book_id)
        return
    end

    local linked_book_ok, linked_book = self.repository:findBookById(book_id)
    if not linked_book_ok or linked_book == nil then
        logger:err("Unable to verify linked book before pushing progress:", book_id)
        return
    end

    if self:isSessionOnlyLink(book_id, linked_book.book_path) then
        logger:warn("Reading progress skipped for an unverified session-only link:", book_id)
        return
    end
    local newly_verified = self:isNewlyVerifiedBook(
        book_id,
        linked_book.book_path,
        linked_book.grimmory_id
    )
    if newly_verified
        and not self:isVerifiedBookLink(linked_book.book_path, linked_book.grimmory_id)
        and not self:verifyRemoteBookFile(linked_book.book_path, linked_book.grimmory_id)
    then
        logger:warn("Reading progress skipped because file identity could not be verified:", book_id)
        return
    end

    local progress_ok, progress = self.repository:getReadingProgress(book_id)

    if not progress_ok or progress == nil then
        logger:dbg("No local reading progress for book:", book_id)
        return
    end

    local sync_status_ok, last_synced_at = self.repository:getBookSyncTimestamp(book_id, "progress")

    if not sync_status_ok then
        logger:err("Unable to get sync status for book, not blindly syncing:", book_id)
        return
    end

    if last_synced_at ~= nil and last_synced_at >= progress.end_time then
        logger:dbg("Book progress already synced, skipping:", book_id, "-", last_synced_at)
        return
    end

    if newly_verified then
        local _, _, remote_progress =
            self.reading_progress_manager:getRemoteProgressForBook(progress.book_path)
        if remote_progress == nil or type(remote_progress.end_time) ~= "number" then
            -- A 404 is ambiguous (unknown hash or no progress), so it is not
            -- safe to treat the remote as empty and push blindly.
            logger:warn("Reading progress lookup was inconclusive; not pushing:", book_id)
            callback({
                state = "progress-inconclusive",
                book_id = book_id,
                book_path = progress.book_path,
                session_only = true,
                reason = "remote-hash-or-progress-unavailable",
            })
            return
        end

        if remote_progress.end_time >= progress.end_time then
            logger:dbg("Remote reading progress is at least as recent, skipping:", book_id)
            return
        end
    end

    logger:info("Synchronizing reading progress for:", book_id, ";", last_synced_at, "->", progress.end_time)
    local ok = self.reading_progress_manager:pushRemoteProgress(progress)

    if ok then
        callback({
            state = "progress-pushed",
            book_path = progress.book_path,
            book_md5 = progress.book_md5,
        })

        self.repository:updateBookSyncTimestamp(book_id, "progress", progress.end_time)
        if newly_verified then
            self:clearNewlyVerifiedBook(book_id, linked_book.book_path)
        end
    else
        callback({
            state = "progress-failed",
            book_path = progress.book_path,
            book_md5 = progress.book_md5,
        })
    end
end

-- Session locations are reported as page numbers.  Grimmory only renders
-- a location it recognises as a page (or an audiobook timestamp), so a
-- CFI would be stored but shown as "-" in the reading session list.
---@param page number | nil
---@return string | nil location
local function page_location(page)
    if type(page) ~= "number" or page < 1 then
        -- A page that isn't known is left out so Grimmory doesn't show
        -- a bogus "Page 0".
        return nil
    end

    return tostring(math.floor(page))
end

---@param session ReadingSession
---@return string | nil start_location
---@return string | nil end_location
local function session_locations(session)
    return page_location(session.start_page), page_location(session.end_page)
end

---@param book_id integer
---@param callback function
function GrimmorySynchronize:pushBookSessions(book_id, callback)
    if not self.settings:getSyncReadingSessions() then
        -- Since the reading session sync is disabled, skip them.
        logger:dbg("Reading sessions skipped because feature is disabled for:", book_id)
        return
    end

    local threshold_pages = self.settings:getSessionThresholdPages()
    local threshold_seconds = self.settings:getSessionThresholdSeconds()

    logger:info("Synchronizing reading sessions for:", book_id)

    local sessions = self.repository:getPendingSessions(book_id)

    if #sessions > 0 and sessions[1].grimmory_id == nil then
        logger:info("Reading sessions not synced, book is not linked to Grimmory:", book_id)
        callback({
            state = "session-unlinked",
            bookPath = sessions[1].book_path,
        })
        return
    end

    for _, session in ipairs(sessions) do
        local total_seconds = session.end_time - session.start_time
        local total_pages = session.end_page - session.start_page + 1

        if total_seconds < threshold_seconds then
            logger:info("Skipped session below time threshold for book", book_id)
            callback({
                state = "session-skip",
                bookPath = session.book_path,
                since = session.end_time,
            })

            -- The session is never going to be recorded, so the watermark
            -- moves past it to keep its events from being re-scanned.
            self.repository:updateBookSyncTimestamp(book_id, "sessions", session.end_time)

        elseif total_pages < threshold_pages then
            logger:info("Skipped session below page threshold for book", book_id)
            callback({
                state = "session-skip",
                bookPath = session.book_path,
                since = session.end_time,
            })

            self.repository:updateBookSyncTimestamp(book_id, "sessions", session.end_time)

        else
            logger:dbg(
                "Recording session",
                session.grimmory_id,
                session.book_path,
                session.start_time,
                session.end_time,
                session.start_progress,
                session.end_progress,
                session.start_page,
                session.end_page
            )

            local start_location, end_location = session_locations(session)

            local ok, body, code = self.api:recordSession(
                session.grimmory_id,
                session.start_time,
                session.end_time,
                session.start_progress,
                session.end_progress,
                start_location,
                end_location,
                BookType.fromPath(session.book_path)
            )

            if not ok and is_ambiguous_failure(code) then
                -- The request may still have been delivered.  Grimmory
                -- doesn't deduplicate sessions, so it's checked before it
                -- would be recorded a second time on a later sync.
                local verify_ok, found = self.api:hasRecordedSession(
                    session.grimmory_id,
                    session.start_time,
                    session.end_time - session.start_time
                )

                if verify_ok and found then
                    logger:info("Session was already recorded despite the error for book:", book_id)
                    ok = true
                end
            end

            if ok then
                logger:info("Session recorded successfully for book:", book_id)

                self.repository:updateBookSyncTimestamp(book_id, "sessions", session.end_time)

                callback({
                    state = "session-recorded",
                    bookPath = session.book_path,
                    since = session.end_time,
                })
            else
                logger:err("Session failed recording with error for book: ", book_id, " - ", body)
                callback({
                    state = "session-error",
                    bookPath = session.book_path,
                    since = session.end_time,
                })

                -- If an error happens for this session we bail early so
                -- retries can happen again later
                break
            end
        end
    end
end

---@param book_path string
---@param book_grimmory_id integer
function GrimmorySynchronize:pushBookAnnotations(book_path, book_grimmory_id)
    local local_annotations = self.reading_annotations:getAnnotations(book_path)

    local modified_grimmory_annotations = self.doc_metadata:getModifiedGrimmoryAnnotations(book_path)

    local is_modified_by_id = {}
    local has_modifications = false
    for _, modified_id in ipairs(modified_grimmory_annotations) do
        is_modified_by_id[tostring(modified_id)] = true
        has_modifications = true
    end

    -- Grimmory can only update the colour, style and note of an
    -- annotation, so the remote copy is needed to tell an edit apart from
    -- a highlight that moved and has to be recreated.
    local remote_annotation_by_id = {}
    if has_modifications then
        local remote_ok, remote_annotations = self.api:getAnnotations(book_grimmory_id)

        if remote_ok then
            for _, remote_annotation in ipairs(remote_annotations or {}) do
                remote_annotation_by_id[tostring(remote_annotation.id)] = remote_annotation
            end
        else
            logger:err("Unable to read annotations before pushing:", book_grimmory_id)
        end
    end

    ---@param annotation GrimmoryAnnotation
    ---@return boolean
    local function is_moved(annotation)
        local remote_annotation = remote_annotation_by_id[tostring(annotation.id)]

        if remote_annotation == nil then
            -- Without the remote copy the safe assumption is that only
            -- the mutable fields changed.
            return false
        end

        return
            remote_annotation.cfi ~= annotation.cfi or
            remote_annotation.text ~= annotation.text
    end

    ---@param annotation GrimmoryAnnotation
    ---@return boolean created
    local function create_annotation(annotation)
        local create_ok, remote_annotation = self.api:createAnnotation(
            book_grimmory_id,
            annotation.cfi,
            annotation.chapter,
            annotation.text,
            annotation.color,
            annotation.style,
            annotation.note
        )

        if create_ok then
            logger:dbg("Created annotation for book:", book_path)
        else
            logger:err("Failed to push annotation", remote_annotation)
        end

        return create_ok
    end

    for _, annotation in ipairs(local_annotations) do
        local annotation_key = annotation.id ~= nil and tostring(annotation.id) or nil

        if annotation_key ~= nil and is_modified_by_id[annotation_key] then
            -- The annotation still exists locally, so it was edited
            -- rather than removed.
            if is_moved(annotation) then
                -- The highlight itself moved, which Grimmory's update
                -- endpoint cannot express, so it is replaced.  The
                -- replacement is created first: dropping the old copy
                -- before the new one exists would lose the highlight
                -- entirely if the connection died in between.
                logger:dbg("Replacing moved annotation in Grimmory:", book_path, "-", annotation.id)

                if create_annotation(annotation) then
                    self.api:deleteAnnotation(annotation.id)

                    self.doc_metadata:removeModifiedGrimmoryAnnotation(book_path, annotation.id)
                else
                    logger:err(
                        "Failed to replace moved annotation, retrying on a later sync:",
                        annotation.id
                    )
                end
            else
                -- Updating in place keeps the Grimmory annotation ID, its
                -- creation date and any web reader links.
                logger:dbg("Updating annotation in Grimmory:", book_path, "-", annotation.id)

                local update_ok = self.api:updateAnnotation(
                    annotation.id,
                    annotation.color,
                    annotation.style,
                    annotation.note
                )

                if update_ok then
                    self.doc_metadata:removeModifiedGrimmoryAnnotation(book_path, annotation.id)
                else
                    logger:err("Failed to update annotation, retrying on a later sync:", annotation.id)
                end
            end

            -- Handled, so it is not deleted as a removed annotation below.
            is_modified_by_id[annotation_key] = nil

        elseif annotation.id == nil then
            -- This is a "new" annotation.
            create_annotation(annotation)
        end
    end

    -- Anything still flagged as modified no longer exists on the device,
    -- which means it was removed and should be removed from Grimmory too.
    for _, modified_id in ipairs(modified_grimmory_annotations) do
        if is_modified_by_id[tostring(modified_id)] then
            logger:dbg("Deleting annotation from Grimmory:", book_path, "-", modified_id)
            self.api:deleteAnnotation(modified_id)

            -- Even if the delete fails - which it does today with a 5xx instead of 404 - we
            -- should continue to remove the annotation and assume it's just gone.
            --
            -- Once this bug (grimmory-tools/grimmory#1858) is fixed we can add the check
            -- back in for the `ok` of `deleteAnnotation` calls.
            self.doc_metadata:removeModifiedGrimmoryAnnotation(book_path, modified_id)
        end
    end
end

---@param book_path string
---@param book_grimmory_id integer
function GrimmorySynchronize:pullBookAnnotations(book_path, book_grimmory_id)
    local annotations_ok, annotations = self.api:getAnnotations(book_grimmory_id)

    if not annotations_ok or annotations == nil then
        logger:err("Failed pulling annotations from Grimmory:", book_grimmory_id)
        return
    end

    -- Anything still flagged as modified failed to push, so Grimmory's
    -- copy is the older one and must not overwrite the device.
    local pending_grimmory_ids = {}
    for _, pending_id in ipairs(self.doc_metadata:getModifiedGrimmoryAnnotations(book_path)) do
        pending_grimmory_ids[tostring(pending_id)] = true
    end

    logger:dbg("Writing annotations to:", book_path)

    self.reading_annotations:applyAnnotations(
        book_path,
        annotations,
        pending_grimmory_ids
    )
end

---@param book_path string
---@param grimmory_id number | nil
---@return boolean
function GrimmorySynchronize:verifyRemoteBookFile(book_path, grimmory_id)
    if grimmory_id == nil or not util.fileExists(book_path) then
        return false
    end

    local local_full_md5 = md5.sumFile(book_path)
    if type(local_full_md5) ~= "string" or local_full_md5 == "" then
        return false
    end

    local cache = self.verified_remote_books or {}
    self.verified_remote_books = cache
    local cache_key = tostring(grimmory_id) .. "\n" .. canonical_path(book_path) .. "\n" .. local_full_md5
    if cache[cache_key] then
        return true
    end

    local temp_path = book_path .. ".grimmory-verify.tmp"
    if util.fileExists(temp_path) then
        logger:warn("Skipping remote file verification because the temporary path exists:", temp_path)
        return false
    end

    local download_ok = self:downloadBook(grimmory_id, temp_path)
    if not download_ok then
        util.removeFile(temp_path)
        return false
    end

    local remote_full_md5 = md5.sumFile(temp_path)
    util.removeFile(temp_path)

    if remote_full_md5 ~= local_full_md5 then
        logger:warn("Local bytes do not match the Grimmory book:", book_path, "-", grimmory_id)
        return false
    end

    cache[cache_key] = true
    return true
end

-- Pushes local annotation changes and pulls back whatever Grimmory has,
-- which is also how annotations created elsewhere reach the device.
---@param book_path string
---@param book_grimmory_id integer
function GrimmorySynchronize:synchronizeBookAnnotations(book_path, book_grimmory_id)
    if not self.settings:getSyncAnnotations() then
        logger:dbg("Annotations skipped because feature is disabled for:", book_path)
        return
    end

    if book_grimmory_id == nil then
        logger:dbg("Annotations skipped because book is not associated:", book_path)
        return
    end

    if self:isSessionOnlyLink(nil, book_path) then
        logger:warn("Annotations skipped for an unverified session-only link:", book_path)
        return
    end
    if self:isNewlyVerifiedBook(nil, book_path, book_grimmory_id)
        and not self:isVerifiedBookLink(book_path, book_grimmory_id)
        and not self:verifyRemoteBookFile(book_path, book_grimmory_id)
    then
        logger:warn("Annotations skipped because file identity could not be verified:", book_path)
        return
    end

    logger:info("Pushing book annotations:", book_path)
    self:pushBookAnnotations(book_path, book_grimmory_id)

    logger:info("Pulling book annotations:", book_path)
    self:pullBookAnnotations(book_path, book_grimmory_id)
end

---@param book_id integer
---@param callback function
function GrimmorySynchronize:pushBookMetadata(book_id, callback)
    self:pushBookProgress(book_id, callback)
    self:pushBookSessions(book_id, callback)
end

-- Annotations live in the sidecar rather than the local database, so the
-- book has to be resolved back to its path before they can be synced.
---@param book_id integer
function GrimmorySynchronize:synchronizeBookAnnotationsById(book_id)
    if not self.settings:getSyncAnnotations() then
        return
    end

    local book_ok, book = self.repository:findBookById(book_id)

    if not book_ok or book == nil then
        logger:err("Unable to look up book for annotation sync:", book_id)
        return
    end

    self:synchronizeBookAnnotations(book.book_path, book.grimmory_id)
end

function GrimmorySynchronize:pushAllPendingBookMetadata(callback, sessions_only)
    if not sessions_only and (self.settings:getSyncReadingSessions() or self.settings:getSyncReadingProgress()) then
        local ok, message = pcall(self.associateUnlinkedBooks, self, callback)
        if not ok then
            logger:err("Failed to automatically link local books:", message)
            callback({
                state = "book-link-error",
                message = message,
            })
        end
    end

    local book_ids = self.repository:getBooksPendingSync(
        self.settings:getSyncReadingSessions(),
        not sessions_only and self.settings:getSyncReadingProgress()
    )

    for index, book_id in ipairs(book_ids) do
        if book_id == nil then
            break
        end

        if sessions_only then
            pcall(self.pushBookSessions, self, book_id, callback)
        else
            pcall(self.pushBookMetadata, self, book_id, callback)
            pcall(self.synchronizeBookAnnotationsById, self, book_id)
        end

        callback({
            state = "push-book-metadata",
            book_id = book_id,
            pushed_books = index,
            total_books = #book_ids,
        })

    end
end

---@param book Book
---@return boolean
function GrimmorySynchronize:isTargetBook(book)
    if not book.primary_file or not book.primary_file.filename then
        return false
    end

    local target_shelves = self.settings:getDownloadTargetShelves() or {}

    if #target_shelves == 0 then
        return true
    end

    if not book.shelves then
        return false
    end

    for _, shelf_id in ipairs(book.shelves) do
        if self:isTargetShelf(shelf_id) then
            return true
        end
    end

    return false
end

function GrimmorySynchronize:isTargetShelf(shelf_id)
    local target_shelves = self.settings:getDownloadTargetShelves() or {}

    if #target_shelves == 0 then
        return true
    end

    for _, shelf in ipairs(target_shelves) do
        if shelf.id == shelf_id then
            return true
        end
    end

    return false
end

function GrimmorySynchronize:synchronizeShelves(callback)
    if not self.settings:getSyncShelves() then
        logger:info("Shelf sync skipped because feature is disabled")
        return
    end

    local ok, shelves = self.api:getShelves()

    if not ok or type(shelves) == "string" then
        logger:err("Could not connect to Grimmory to get shelves", shelves)
        return
    end

    local shelf_id_to_name = {}
    local shelf_name_to_id = {}

    -- Make sure we have our unique shelf names and ID mappings
    for _, shelf in ipairs(shelves) do
        if shelf.id and shelf.name then
            local shelf_name = shelf.name

            logger:dbg("Shelf received from Grimmory", shelf.id, shelf_name)

            -- If there's a shelf with a duplicate name, we can't support
            -- that in koreader.  Instead, add something to the shelf name
            -- until it's unique.
            local unique_shelf_name = shelf_name
            local unique_shelf_index = 0
            while shelf_name_to_id[unique_shelf_name:lower()] do
                unique_shelf_index = unique_shelf_index + 1
                unique_shelf_name = shelf_name .. " (" .. unique_shelf_index .. ")"
            end

            if unique_shelf_name ~= shelf_name then
                logger:dbg("Duplicate shelf name found", shelf_name, "- used new name", unique_shelf_name)
            end

            shelf_name_to_id[unique_shelf_name:lower()] = shelf.id

            -- use tostring to get a sparse table
            shelf_id_to_name[tostring(shelf.id)] = unique_shelf_name
        end
    end

    -- Read through existing collections and compare against shelves
    for collection_name, _ in pairs(ReadCollection.coll) do
        local shelf_id = ReadCollection.coll_settings[collection_name].connectorId

        if shelf_id then
            if shelf_id_to_name[tostring(shelf_id)] then
                local shelf_name = shelf_id_to_name[tostring(shelf_id)]

                -- This collection exists as a shelf so we should update it
                -- if there's anything that needs to change.
                if shelf_name:lower() ~= collection_name:lower() then
                    -- This collection has been renamed!
                    logger:info("Renaming collection to match shelf name:", collection_name, ";", shelf_name)

                    ReadCollection:renameCollection(collection_name, shelf_name)

                    callback({
                        state = "shelf-rename",
                        shelf_id = shelf_id,
                        shelf_name = shelf_name,
                    })
                end
            else
                logger:info("Disconnecting collection from shelf:", collection_name)
                -- This was a shelf but the shelf is gone in the connector
                -- Don't delete the shelf but break the connection.
                ReadCollection.coll_settings[collection_name].connectorId = nil

                -- Set the shelf ID to nil so the block below will pick
                -- it up if it's a shelf being deleted and recreated
                shelf_id = nil

                callback({
                    state = "shelf-disconnect",
                    shelf_id = shelf_id,
                    shelf_name = collection_name,
                })
            end
        end

        if shelf_id == nil and shelf_name_to_id[collection_name:lower()] then
            -- If there is no shelf attached to this collection but we
            -- know one exists we should attach it.
            shelf_id = shelf_name_to_id[collection_name:lower()]

            logger:info(
                "Found an existing collection that can be attached to a shelf:",
                collection_name, ";" , shelf_id
            )

            ReadCollection.coll_settings[collection_name].connectorId = shelf_id

            callback({
                state = "shelf-connect",
                shelf_id = shelf_id,
                shelf_name = collection_name,
            })
        end
    end

    -- Make sure every shelf has a collection and create them if not
    for shelf_id, shelf_name in pairs(shelf_id_to_name) do
        if not ReadCollection.coll_settings[shelf_name] then
            logger:info("Adding a collection from a shelf", shelf_name, shelf_id)

            ReadCollection:addCollection(shelf_name)
            ReadCollection.coll_settings[shelf_name].connectorId = shelf_id

            callback({
                state = "shelf-add",
                shelf_id = shelf_id,
                shelf_name = shelf_name,
            })
        end
    end

    -- Persist collections to the database now that we've finished our sync
    ReadCollection:write()
end

function GrimmorySynchronize:removeEmptyShelves(callback)
    if self.settings:getSyncRetainEmptyShelves() then
        logger:info("Shelf clean up sync skipped because feature is disabled")
        return
    end

    -- Read through existing collections and compare against shelves
    for collection_name, _ in pairs(ReadCollection.coll) do
        local shelf_id = ReadCollection.coll_settings[collection_name].connectorId
        local books = ReadCollection:getOrderedCollection(collection_name)

        if shelf_id and #books == 0 then
            -- This is a grimmory shelf and is empty
            logger:info("Removing empty shelf:", collection_name)

            callback({
                state = "shelf-remove",
                shelf_id = shelf_id,
                shelf_name = collection_name,
            })

            ReadCollection:removeCollection(collection_name)
        end
    end

    -- Persist collections to the database now that we've finished our sync
    ReadCollection:write()
end

function GrimmorySynchronize:pullBookProgress(book_path, grimmory_id, book_id, reused_book)
    if not self.settings:getSyncReadingProgress() then
        return
    end

    if self:isSessionOnlyLink(nil, book_path) then
        logger:warn("Reading progress skipped for an unverified session-only link:", book_path)
        return
    end

    local newly_verified = self:isNewlyVerifiedBook(book_id, book_path, grimmory_id)
    if newly_verified
        and not self:isVerifiedBookLink(book_path, grimmory_id)
        and not self:verifyRemoteBookFile(book_path, grimmory_id)
    then
        logger:warn("Reading progress skipped because file identity could not be verified:", book_path)
        return
    end

    if (reused_book or newly_verified)
        and self.doc_metadata
        and self.doc_metadata.getDocSettings
    then
        local sidecar = self.doc_metadata:getDocSettings(book_path)
        if sidecar:readSetting("percent_finished") ~= nil
            or sidecar:readSetting("last_xpointer") ~= nil
            or sidecar:readSetting("last_page") ~= nil
        then
            logger:warn("Reading progress skipped because local sidecar has no comparable timestamp:", book_path)
            return
        end
    end

    local local_progress = nil
    if reused_book and book_id ~= nil then
        local progress_ok
        progress_ok, local_progress = self.repository:getReadingProgress(book_id)
        if not progress_ok then
            logger:warn("Reading progress skipped because local progress could not be read:", book_path)
            return
        end
    end

    local _, _, progress = self.reading_progress_manager:getRemoteProgressForBook(book_path)

    if progress == nil or type(progress.end_time) ~= "number" then
        logger:warn("Reading progress lookup was inconclusive; preserving local position:", book_path)
        return
    end

    if local_progress == nil then
        local_progress = self.reading_progress_manager:getLocalProgressForBook(book_path)
    end
    if local_progress ~= nil
        and type(local_progress.end_time) == "number"
        and local_progress.end_time >= progress.end_time
    then
        logger:dbg("Local reading progress is at least as recent, skipping pull:", book_path)
        return
    end

    self.reading_progress_manager:applyProgress(progress)
end

function GrimmorySynchronize:downloadBook(book_id, download_path)
    local success, result, message = pcall(function()
        return self.api:downloadBook(book_id, download_path)
    end)

    if not success then
        logger:err("Book download failed:", book_id, " - ", result)
        return false, result
    end

    if not result then
        return false, message
    end

    return true, nil
end

---@param local_books GrimmoryLocalBook[]
---@return table
function GrimmorySynchronize:prepareLocalBookCandidates(local_books)
    local candidates = { identifiers_by_path = {} }

    for _, local_book in ipairs(local_books or {}) do
        if is_current_local_book(local_book) then
            local identifiers = nil
            if self.doc_metadata.getIdentifiers then
                identifiers = self.doc_metadata:getIdentifiers(local_book.book_path)
            end
            candidates.identifiers_by_path[canonical_path(local_book.book_path)] = identifiers or {}

            table.insert(candidates, {
                book = local_book,
                identifiers = identifiers,
                used = false,
            })
        end
    end

    return candidates
end

function GrimmorySynchronize:getCachedIdentifiers(book_path, candidates)
    if not self.doc_metadata.getIdentifiers then
        return {}
    end

    candidates = candidates or { identifiers_by_path = {} }
    candidates.identifiers_by_path = candidates.identifiers_by_path or {}
    local key = canonical_path(book_path)
    local identifiers = candidates.identifiers_by_path[key]
    if identifiers == nil then
        identifiers = self.doc_metadata:getIdentifiers(book_path) or {}
        candidates.identifiers_by_path[key] = identifiers
    end

    return identifiers
end

function GrimmorySynchronize:findLocalBookMatch(book, candidates)
    if candidates == nil then
        local ok, local_books = self.repository:getUnlinkedBooks()
        if not ok then
            error("Could not read unlinked local books")
        end

        candidates = self:prepareLocalBookCandidates(local_books)
    end

    local wanted_extension = file_extension(book.primary_file and book.primary_file.filename)
    if wanted_extension == nil then
        return nil
    end

    for _, candidate in ipairs(candidates) do
        local local_book = candidate.book
        if not candidate.used and file_extension(local_book.book_path) == wanted_extension then
            local matched = false
            if candidate.identifiers ~= nil then
                matched = identifiers_match(candidate.identifiers, book)
            end

            if matched then
                candidate.used = true
                return local_book.book_path
            end
        end
    end

    return nil
end

---@param book Book
---@param candidates table | nil
---@param preferred_directory string | nil
---@return string download_path
function GrimmorySynchronize:getBookDownloadPath(book, candidates, preferred_directory)
    local wanted_extension = file_extension(book.primary_file and book.primary_file.filename)

    local existing_book_ok, existing_books = self.repository:findBooksByGrimmoryId(book.id)
    if existing_book_ok then
        for _, local_book in ipairs(existing_books) do
            if wanted_extension ~= nil
                and file_extension(local_book.book_path) == wanted_extension
                and is_current_local_book(local_book)
                and (
                    preferred_directory == nil
                        and not self:isBatchManagedDownload(local_book.book_path)
                    or preferred_directory ~= nil
                        and is_within_directory(local_book.book_path, preferred_directory)
                )
            then
                return local_book.book_path, true
            end
        end
    end

    if preferred_directory == nil then
        local local_match = self:findLocalBookMatch(book, candidates)
        if local_match ~= nil then
            return local_match, false
        end
    end

    local download_directory = preferred_directory or self.settings:getDownloadDirectory()

    if not download_directory or download_directory == "" then
        error("Download directory is invalid")
    end

    local path_separator = download_directory:sub(-1) == "/" and "" or "/"

    if book.primary_file then
        local download_path = download_directory .. path_separator ..
            util.getSafeFilename(book.primary_file.filename)

        -- If this path doesn't exist yet, we're good, bail early
        if not util.fileExists(download_path) then
            return download_path
        end

        -- If the path exists we have to check to make sure that it is actually the book we care about
        if wanted_extension ~= nil
            and file_extension(download_path) == wanted_extension
            and identifiers_match(self:getCachedIdentifiers(download_path, candidates), book)
        then
            -- Reuse is non-destructive; it remains a session-only link until
            -- a server file hash can verify byte compatibility.
            return download_path, false
        end
    end

    -- At this point we need a fallback name.  `downloaded-${BOOK_ID}.${EXT}` is not
    -- great but I don't know a better safe way off hand.

    local extension_suffix = nil

    if book.primary_file ~= nil then
        extension_suffix = util.getFileNameSuffix(book.primary_file.filename)
    end

    if extension_suffix == "" or extension_suffix == nil then
        extension_suffix = "bin"
    end

    local download_path = download_directory .. path_separator ..
        "downloaded-" .. tonumber(book.id) .. "." .. extension_suffix

    -- If this path doesn't exist yet, we're good?
    if not util.fileExists(download_path) then
        return download_path
    end

    -- Okay, this file exists.  It's GOT to be our file, though, right?
    if wanted_extension ~= nil
        and file_extension(download_path) == wanted_extension
        and identifiers_match(self:getCachedIdentifiers(download_path, candidates), book)
    then
        return download_path, false
    end

    -- Never let a download overwrite an unrelated file at the fallback path.
    error("Download path already exists and could not be verified: " .. download_path)
end

---@param book_path string
---@param shelves integer[]
function GrimmorySynchronize:associateWithShelves(book_path, shelves)
    local local_shelves = {}
    local shelf_id_to_name = {}
    for collection_name, _ in pairs(ReadCollection.coll) do
        local shelf_id = ReadCollection.coll_settings[collection_name].connectorId

        if shelf_id then
            shelf_id_to_name[tostring(shelf_id)] = collection_name

            if ReadCollection.coll[collection_name][book_path] ~= nil then
                local_shelves[collection_name] = true
            end
        end
    end

    local remote_shelves = {}
    for _, shelf_id in ipairs(shelves) do
        local collection_name = shelf_id_to_name[tostring(shelf_id)]

        if collection_name then
            remote_shelves[collection_name] = true

            if not local_shelves[collection_name] then
                logger:dbg("Adding book to collection:", book_path, collection_name)
                ReadCollection:addItem(book_path, collection_name)
            end
        end
    end

    -- Remove any current collections that are not current shelves.
    for collection_name, _ in pairs(local_shelves) do
        if not remote_shelves[collection_name] then
            logger:dbg("Removing book from collection:", book_path, collection_name)
            ReadCollection:removeItem(book_path, collection_name)
        end
    end
end

---@param book_path string
---@return integer | nil grimmory_id
function GrimmorySynchronize:associateBook(book_path)
    local local_identifiers = self:getCachedIdentifiers(book_path)
    for book in self.api:getBooks() do
        if identifiers_match(local_identifiers, book) then
            if not self:markSessionOnlyPath(book_path, nil, book.id) then
                logger:err("Unable to persist session-only link; leaving book unlinked:", book_path)
                return nil
            end

            local ok, local_book_id = self.repository:upsertBook(book_path, nil)

            if not ok then
                logger:err("Failed to write book association:", book_path)
                return nil
            end

            local existing_ok, existing_book = self.repository:findBookById(local_book_id)
            if not existing_ok or not existing_book then
                return nil
            end

            if existing_book.grimmory_id ~= nil and existing_book.grimmory_id ~= book.id then
                logger:warn("Refusing to replace an existing Grimmory association:", book_path)
                return nil
            end

            if not self:markSessionOnlyBook(
                local_book_id,
                book_path,
                util.partialMD5(book_path)
            ) then
                logger:err("Unable to persist session-only link; leaving book unlinked:", book_path)
                return nil
            end

            if existing_book.grimmory_id == nil
                and not self.repository:linkBook(local_book_id, book.id)
            then
                return nil
            end

            return book.id, true
        end
    end

    return nil
end

---@param callback function
function GrimmorySynchronize:associateUnlinkedBooks(callback)
    local ok, unlinked_books = self.repository:getUnlinkedBooks(true)
    if not ok then
        error("Could not read unlinked books with reading activity")
    end

    local remaining = {}
    for _, book in ipairs(unlinked_books) do
        if is_current_local_book(book) then
            local identifiers = self:getCachedIdentifiers(book.book_path)
            table.insert(remaining, {
                book = book,
                identifiers = identifiers,
            })
        else
            logger:warn("Cannot link reading activity for a missing or changed book:", book.book_path)
            callback({ state = "session-unlinked", bookPath = book.book_path })
        end
    end

    if #remaining == 0 then
        return
    end

    local candidates = {}
    for _, candidate in ipairs(remaining) do
        if candidate.identifiers ~= nil then
            table.insert(candidates, candidate)
        end
    end

    local catalog_needed = false
    for _, candidate in ipairs(candidates) do
        if has_matchable_identifier(candidate.identifiers or {}) then
            catalog_needed = true
            break
        end
    end
    if not catalog_needed then
        for _, candidate in ipairs(remaining) do
            callback({
                state = "session-unlinked",
                bookPath = candidate.book.book_path,
            })
        end
        return
    end

    -- Stream the catalog once for all candidates, stopping as soon as every book is matched.
    for book in self.api:getBooks() do
        for index = #remaining, 1, -1 do
            local candidate = remaining[index]
            local local_book = candidate.book
            local matches = identifiers_match(candidate.identifiers or {}, book)

            if matches then
                -- Link the existing row so history recorded under an older path spelling stays attached.
                local marker_saved = self:markSessionOnlyBook(
                    local_book.id,
                    local_book.book_path,
                    local_book.book_md5
                )
                local linked = marker_saved and self.repository:linkBook(local_book.id, book.id)
                if linked then
                    logger:info("Linked local book to Grimmory:", local_book.book_path, "-", book.id)
                    callback({
                        state = "book-linked",
                        book_id = local_book.id,
                        book_path = local_book.book_path,
                        grimmory_id = book.id,
                        session_only = true,
                    })
                else
                    logger:err("Failed to write book association:", local_book.book_path)
                    callback({
                        state = "book-link-error",
                        book_path = local_book.book_path,
                    })
                end
                table.remove(remaining, index)
            end
        end

        if #remaining == 0 then
            return
        end
    end

    for _, candidate in ipairs(remaining) do
        local book = candidate.book
        logger:info("No Grimmory match for local reading activity:", book.book_path)
        callback({ state = "session-unlinked", bookPath = book.book_path })
    end
end

---@param book_path string
---@param grimmory_id number
function GrimmorySynchronize:refreshBook(book_path, book_id, grimmory_id)
    local session_only = self:isSessionOnlyLink(book_id, book_path)

    if session_only then
        local remote_book = nil
        for book in self.api:getBooks() do
            if tostring(book.id) == tostring(grimmory_id) then
                remote_book = book
                break
            end
        end

        local remote_extension = file_extension(
            remote_book and remote_book.primary_file and remote_book.primary_file.filename
        )
        if remote_book == nil or remote_extension ~= file_extension(book_path) then
            return false, "Cannot refresh a session-only link with a different or unknown file format"
        end
    end

    local temp_path = book_path .. ".tmp"

    -- Download book to temp path
    local download_ok, download_message = self:downloadBook(grimmory_id, temp_path)
    if not download_ok then
        util.removeFile(temp_path)
        return false, download_message
    end

    local temp_md5 = md5.sumFile(temp_path)
    local book_md5 = md5.sumFile(book_path)

    if temp_md5 == book_md5 then
        -- Things were completely the same so we can delete the temp file
        logger:info("File is identical with Grimmory:", book_path, "-", temp_md5)
        util.removeFile(temp_path)
        if session_only then
            local current_partial_md5 = util.partialMD5(book_path)
            if type(current_partial_md5) ~= "string"
                or not self:markNewlyVerifiedBook(
                    book_id,
                    book_path,
                    current_partial_md5,
                    grimmory_id
                )
            then
                return false, "Unable to persist verified book identity"
            end
        end
        return true, book_id
    end

    if session_only then
        -- Matching extensions are necessary but not sufficient proof that an
        -- ISBN/ASIN-linked local copy is the same document. Preserve it unless
        -- the downloaded bytes are exactly identical.
        util.removeFile(temp_path)
        logger:warn("Refusing to overwrite a session-only local book:", book_path)
        return false, "Cannot verify the server file hash; local book was preserved"
    end

    local temp_partial_md5 = util.partialMD5(temp_path)
    local current_partial_md5 = util.partialMD5(book_path)
    local backup_path = book_path .. ".bak"

    if util.fileExists(backup_path) then
        logger:dbg("Cleaning up existing backup file")
        util.removeFile(backup_path)
    end

    local managed = self:isManagedDownload(book_path)
    local managed_path = canonical_path(book_path)
    local previous_owner = managed
        and self.settings.data.managed_downloads[managed_path]
        or nil
    if managed and not self:markManagedDownload(
        book_path,
        grimmory_id,
        temp_partial_md5,
        temp_md5
    ) then
        util.removeFile(temp_path)
        return false, "Unable to persist refreshed download ownership"
    end

    local finalize_ok, finalize_message = pcall(function()
        local backup_ok, backup_message = os.rename(book_path, backup_path)
        if not backup_ok then
            error(backup_message)
        end

        local move_ok, move_message = os.rename(temp_path, book_path)
        if not move_ok then
            error(move_message)
        end

        if temp_partial_md5 ~= current_partial_md5 then
            local update_book_ok, update_book_message =
                self.repository:updateBook(book_id, temp_partial_md5)
            if not update_book_ok then
                error(update_book_message)
            end
        end
    end)

    if not finalize_ok then
        if util.fileExists(backup_path) then
            os.rename(backup_path, book_path)
        end
        if managed and previous_owner ~= nil then
            self.settings.data.managed_downloads[managed_path] = previous_owner
            self.settings:write()
        end
        util.removeFile(temp_path)
        logger:err("Failed to replace files:", book_path, finalize_message)
        return false, finalize_message
    end

    util.removeFile(backup_path)
    util.removeFile(temp_path)
    return true, book_id
end

function GrimmorySynchronize:pullBookProperties(path, book_id, grimmory_id, callback)
    if grimmory_id == nil or self:isSessionOnlyLink(book_id, path) then
        return false
    end

    local cache_key = tostring(grimmory_id)
    local cached = self.book_properties_cache and self.book_properties_cache[cache_key]
    if cached == nil then
        local ok, fetch_ok, properties = pcall(self.api.getBookProperties, self.api, grimmory_id)
        if not ok then
            cached = { ok = false, message = tostring(fetch_ok) }
        elseif fetch_ok == false then
            cached = { ok = false, message = tostring(properties or "Could not fetch Grimmory book metadata") }
        elseif type(fetch_ok) == "table" then
            cached = { ok = true, properties = fetch_ok }
        elseif not properties or type(properties) ~= "table" then
            cached = { ok = false, message = "Could not fetch Grimmory book metadata" }
        else
            cached = { ok = true, properties = properties }
        end
        if self.book_properties_cache then
            self.book_properties_cache[cache_key] = cached
        end
    end

    if not cached.ok then
        if type(callback) == "function" then
            callback({
                state = "metadata-error",
                book_path = path,
                message = cached.message,
            })
        else
            logger:warn("Could not fetch Grimmory book metadata:", cached.message)
        end
        return false
    end
    if next(cached.properties) == nil then
        return false
    end

    if type(callback) == "function" then
        callback({
            state = "metadata-properties",
            book_path = path,
            properties = cached.properties,
        })
    end
    return true
end

function GrimmorySynchronize:pullBatchBookProperties(callback)
    for path, download in pairs(self.settings.data.managed_downloads or {}) do
        local id = tonumber(download.grimmory_id)
        if download.batch_download == true and id ~= nil and self:isVerifiedBookLink(path, id) then
            self:pullBookProperties(path, nil, id, callback)
        end
    end
end

---@param book Book
---@param candidates table | nil
---@param preferred_directory string | nil
---@return string download_path
---@return boolean is_downloaded
---@return boolean session_only
---@return boolean metadata_updated
function GrimmorySynchronize:pullBook(book, candidates, preferred_directory, callback, new_books_only)
    local book_exists = false
    local is_downloaded = false
    local metadata_updated = false

    local download_path, established_link =
        self:getBookDownloadPath(book, candidates, preferred_directory)

    -- TODO: Search through known books from collections for this book
    --       If found, set the `download path to that value.

    if download_path ~= nil and util.fileExists(download_path) then
        book_exists = true
    end

    if book_exists and new_books_only then
        return download_path, false, self:isSessionOnlyLink(nil, download_path), false
    end

    if not book_exists then
        if download_path ~= nil then
            is_downloaded = true

            logger:dbg("Downloading book", book.id, "to", download_path)

            local staged_path = nil
            local destination_path = download_path
            if preferred_directory ~= nil then
                staged_path = download_path .. ".grimmory-batch.tmp"
                if util.fileExists(staged_path) then
                    local removed = util.removeFile(staged_path)
                    if not removed and util.fileExists(staged_path) then
                        error("Unable to remove interrupted batch download: " .. staged_path)
                    end
                end
                destination_path = staged_path
            end

            local ok, message = self:downloadBook(book.id, destination_path)
            if ok then
                if staged_path ~= nil then
                    local renamed, rename_error = os.rename(staged_path, download_path)
                    if not renamed then
                        util.removeFile(staged_path)
                        error("Unable to finalize batch download: " .. tostring(rename_error))
                    end
                end

                logger:info("Book downloaded:", book.id, " - ", download_path)
                book_exists = true
                if not self:markManagedDownload(
                    download_path,
                    book.id,
                    nil,
                    nil,
                    preferred_directory ~= nil
                ) then
                    error("Unable to persist managed download ownership; keeping the file")
                end
                if not self:markNewlyVerifiedPath(download_path, nil, book.id) then
                    error("Unable to persist verified book identity; keeping the file")
                end
            else
                if staged_path ~= nil then
                    util.removeFile(staged_path)
                end
                error(message)
            end
        else
            error("Download path could not be found")
        end
    end

    if book_exists and download_path then
        local session_only = false
        if not is_downloaded and not established_link then
            session_only = true
            if not self:markSessionOnlyPath(download_path, nil, book.id) then
                error("Unable to persist session-only link; leaving book unlinked")
            end
        end

        local _, local_book_id, existing_grimmory_id = self.repository:upsertBook(download_path, nil)
        if local_book_id == nil then
            error("Could not track downloaded or reused book")
        end

        if existing_grimmory_id ~= nil and existing_grimmory_id ~= book.id then
            error("Refusing to replace an existing Grimmory association")
        end

        local verified_download = self:isVerifiedBookLink(download_path, book.id)
        if preferred_directory ~= nil and verified_download
            and not self:isBatchManagedDownload(download_path)
            and not self:markManagedDownload(download_path, book.id, nil, nil, true)
        then
            error("Unable to persist batch download ownership; keeping the file")
        end
        local mark_newly_verified = not established_link and is_downloaded
        if not verified_download and session_only then
            if not self:markSessionOnlyBook(local_book_id, download_path, util.partialMD5(download_path)) then
                error("Unable to persist session-only link; leaving book unlinked")
            end
        end

        if existing_grimmory_id == nil
            and not self.repository:linkBook(local_book_id, book.id)
        then
            error("Could not link book to Grimmory")
        end

        if mark_newly_verified then
            if not self:markNewlyVerifiedBook(
                local_book_id,
                download_path,
                util.partialMD5(download_path),
                book.id
            ) then
                error("Unable to persist verified book identity; leaving book unlinked")
            end
        elseif verified_download
            and not self:clearSessionOnlyMarkersForVerifiedBook(local_book_id, download_path)
        then
            error("Unable to clear stale session-only link after verifying book identity")
        end

        -- After we're done, if the book exists we should attach it
        -- to associated shelves. Progress remains untouched until the
        -- server can prove this file's hash belongs to this book.
        if not new_books_only then
            self:associateWithShelves(download_path, book.shelves or {})
            self:pullBookProgress(download_path, book.id, local_book_id, not is_downloaded)
            metadata_updated = self:pullBookProperties(
                download_path,
                local_book_id,
                book.id,
                callback
            )
        end
    end

    return download_path, is_downloaded, self:isSessionOnlyLink(nil, download_path), metadata_updated
end

---@param shelf GrimmoryTargetShelf
---@return string
local function getShelfDirectoryName(shelf)
    local name = tostring(shelf.directory_name or shelf.name or "")
        :gsub("[/\\:%*%?\"<>|%c]", "_")
        :gsub("^%s+", "")
        :gsub("%s+$", "")
        :gsub("[%. ]+$", "")

    if name == "" or name == "." or name == ".." then
        name = "shelf"
    end

    if shelf.directory_name == nil then
        name = name .. " (" .. tostring(shelf.id) .. ")"
    end
    return name
end

---@param shelves GrimmoryTargetShelf[]
---@param callback function
---@return table summary
function GrimmorySynchronize:downloadShelves(shelves, callback)
    self.book_properties_cache = {}
    if type(shelves) ~= "table" or #shelves == 0 then
        error("No shelves were selected for download")
    end

    local download_directory = self.settings:getDownloadDirectory()
    if not download_directory or download_directory == "" then
        error("Download directory is not set")
    end

    local directory_exists, directory_error_message = util.makePath(download_directory)
    if not directory_exists then
        error("Failed to create download directory: " .. tostring(directory_error_message))
    end

    local selected_shelves = {}
    local shelf_by_id = {}
    local used_directory_names = {}

    for _, shelf in ipairs(shelves) do
        if shelf.id == nil then
            error("A selected shelf has no ID")
        end

        local shelf_id = tostring(shelf.id)
        if shelf_by_id[shelf_id] == nil then
            local directory_name = getShelfDirectoryName(shelf)
            local unique_name = directory_name
            local collision_index = 0

            while used_directory_names[unique_name:lower()] do
                collision_index = collision_index + 1
                unique_name = directory_name .. " (" .. shelf_id .. ")"
                if collision_index > 1 then
                    unique_name = unique_name .. " " .. collision_index
                end
            end

            local selected = {
                id = shelf.id,
                name = shelf.name,
                directory = download_directory:gsub("/+$", "") .. "/" .. unique_name,
                books = {},
            }
            table.insert(selected_shelves, selected)
            shelf_by_id[shelf_id] = selected
            used_directory_names[unique_name:lower()] = true
        end
    end

    for book in self.api:getBooks() do
        if book.primary_file and book.primary_file.filename and type(book.shelves) == "table" then
            local matched_shelves = {}
            for _, shelf_id in ipairs(book.shelves) do
                local selected = shelf_by_id[tostring(shelf_id)]
                local selected_id = selected and tostring(selected.id)
                if selected ~= nil and not matched_shelves[selected_id] then
                    table.insert(selected.books, book)
                    matched_shelves[selected_id] = true
                end
            end
        end
    end

    local total = 0
    for _, shelf in ipairs(selected_shelves) do
        total = total + #shelf.books
    end

    local summary = {
        total = total,
        downloaded = 0,
        existing = 0,
        failed = 0,
        shelf_errors = 0,
    }

    callback({
        state = "batch-start",
        total = total,
        shelves = #selected_shelves,
    })

    local completed = 0
    local candidates = { identifiers_by_path = {} }

    for _, shelf in ipairs(selected_shelves) do
        local folder_ok, folder_error = util.makePath(shelf.directory)
        if not folder_ok then
            local folder_message = folder_error or "Unknown error creating shelf directory"
            summary.shelf_errors = summary.shelf_errors + 1
            logger:err("Failed to create shelf download directory:", shelf.directory, "-", folder_message)

            if #shelf.books == 0 then
                callback({
                    state = "batch-shelf-error",
                    shelf_id = shelf.id,
                    shelf_name = shelf.name,
                    message = folder_message,
                })
            end

            for _, book in ipairs(shelf.books) do
                completed = completed + 1
                summary.failed = summary.failed + 1
                callback({
                    state = "batch-book-error",
                    shelf_id = shelf.id,
                    shelf_name = shelf.name,
                    book_id = book.id,
                    book_filename = book.primary_file.filename,
                    message = folder_message,
                    completed = completed,
                    total = total,
                })
            end
        else
            for _, book in ipairs(shelf.books) do
                local pull_ok, path_or_message, downloaded, _, metadata_updated = pcall(
                    self.pullBook,
                    self,
                    book,
                    candidates,
                    shelf.directory,
                    callback
                )
                completed = completed + 1

                if pull_ok then
                    if downloaded then
                        summary.downloaded = summary.downloaded + 1
                    else
                        summary.existing = summary.existing + 1
                    end

                    callback({
                        state = downloaded and "batch-book-downloaded" or "batch-book-existing",
                        shelf_id = shelf.id,
                        shelf_name = shelf.name,
                        book_id = book.id,
                        book_path = path_or_message,
                        metadata_updated = metadata_updated,
                        completed = completed,
                        total = total,
                    })
                else
                    summary.failed = summary.failed + 1
                    logger:err("Book failed to download from shelf:", shelf.name, book.id, "-", path_or_message)
                    callback({
                        state = "batch-book-error",
                        shelf_id = shelf.id,
                        shelf_name = shelf.name,
                        book_id = book.id,
                        book_filename = book.primary_file.filename,
                        message = path_or_message,
                        completed = completed,
                        total = total,
                    })
                end
            end
        end
    end

    ReadCollection:write()
    return summary
end

---@param book_path string
function GrimmorySynchronize:removeBook(book_path)
    logger:info("Removing book at:", book_path)

    -- Remove book file
    local ok = util.removeFile(book_path)

    if not ok then
        logger:err("Failed to remove file at:", book_path)
        return
    end

    -- Remove from all collections (skip writes)
    ReadCollection:removeItem(book_path, nil, true)

    -- Remove sidecar
    self.doc_metadata:purge(book_path)
end

function GrimmorySynchronize:pullBooks(callback, new_books_only)
    if not self.settings:getDownloadsBooks() then
        logger:info("Book download skipped because feature is disabled")
        return
    end

    local download_directory = self.settings:getDownloadDirectory()
    if not download_directory or download_directory == "" then
        logger:err("Book download skipped because download directory is not set")
        return
    end

    -- Ensure that the download directory exists
    local directory_exists, directory_error_message = util.makePath(download_directory)
    if not directory_exists then
        logger:err("Failed to create download directory", directory_error_message)
        error("Failed to create download directory", directory_error_message)
        return
    end

    local candidates_ok, unlinked_books = self.repository:getUnlinkedBooks()
    if not candidates_ok then
        error("Could not read local books before download sync")
    end
    -- Hash and read local identifiers once per run rather than for every
    -- remote book. Candidate records are marked used after a local match.
    local local_candidates = self:prepareLocalBookCandidates(unlinked_books)

    local seen_books = {}
    local seen_grimmory_ids = {}

    for book, element_count, total_books in self.api:getBooks(not new_books_only) do
        if not new_books_only and type(book.properties) == "table" then
            self.book_properties_cache[tostring(book.id)] = { ok = true, properties = book.properties }
        end
        if self:isTargetBook(book) then
            seen_grimmory_ids[tostring(book.id)] = true

            local pull_ok, pull_path_or_message, is_downloaded, session_only, metadata_updated =
                pcall(self.pullBook, self, book, local_candidates, nil, callback, new_books_only)
            if pull_ok then
                seen_books[pull_path_or_message] = true

                callback({
                    state = is_downloaded and "book-downloaded" or "book-pull-metadata",
                    book_id = book.id,
                    book_path = pull_path_or_message,
                    viewed_books = element_count,
                    total_books = total_books,
                    session_only = session_only,
                    metadata_updated = metadata_updated,
                })
            else
                logger:err("Book failed to pull:", book.id, "-", pull_path_or_message)
                callback({
                    state = "book-error",
                    book_id = book.id,
                    message = pull_path_or_message,
                    viewed_books = element_count,
                    total_books = total_books,
                })
            end
        end
    end

    if new_books_only then
        return
    end

    logger:dbg("Checking existing books on disk in download directory")

    -- Iterate through books in download directory and
    -- remove when not in the `seen_books` set
    util.findFiles(
        download_directory,
        function(path)
            local ok, result = pcall(function()
                if path:match("%.sdr/") then
                    -- Ignore sidecar directory
                    return
                end

                if seen_books[path] then
                    -- We saw this specific file and can skip
                    -- We don't need to do the database lookup
                    return
                end

                -- Cleanup ownership is deliberately independent of a
                -- Grimmory ID link: sideloaded files may be linked for
                -- reading sessions but must never be treated as downloads.
                if self:isBatchManagedDownload(path) then
                    -- Batch folders are independent copies, not part of the
                    -- regular sync target's cleanup scope.
                    return
                end

                if not self:isManagedDownload(path) then
                    return
                end

                local partial_md5 = util.partialMD5(path)
                local found_ok, _, grimmory_id = self.repository:findBookByFile(path, partial_md5)

                if not found_ok or not grimmory_id then
                    -- Skip file, not tracked in database for some reason
                    logger:dbg("Skipping file removal, not in database:", path, partial_md5)
                    return
                end

                if seen_grimmory_ids[tostring(grimmory_id)] then
                    -- We saw this Grimmory ID as a valid book to keep on-device.
                    return
                end

                logger:dbg("Book removed from upstream:", path)

                if self.settings:getDownloadRemoveBooks() then
                    self:removeBook(path)
                else
                    -- Even if we don't remove the book we should remove it
                    -- from all Grimmory shelves.
                    self:associateWithShelves(path, {})
                end
            end)

            if not ok then
                logger:err("Failed during cleanup:", path, "-", result)
            end
        end,
        true
    )

    -- During pulling books we may have updated the collections that
    -- books are in which need to be persisted to disk
    ReadCollection:write()
end

---@return boolean ok
function GrimmorySynchronize:checkForHealthyServer()
    local ok, version = self.api:getServerVersion()

    if not ok then
        logger:err("Failed to contact server, cannot sync:", version)
        return false
    end

    return true
end

function GrimmorySynchronize:synchronizeQuick(callback)
    if not self:checkForHealthyServer() then
        error("Cannot connect to valid server")
    end

    self:pushAllPendingBookMetadata(callback, true)
    self:pullBooks(callback, true)
end

function GrimmorySynchronize:synchronizeAll(callback)
    self.book_properties_cache = {}
    if not self:checkForHealthyServer() then
        return error("Cannot connect to valid server")
    end

    -- First, tell Grimmory about all of our reading
    logger:info("Pushing pending book metadata")
    self:pushAllPendingBookMetadata(callback)

    -- Send anything waiting in the upload folder before the shelves are
    -- read, so a freshly uploaded book can be shelved and pulled back in
    -- the same sync.
    if self.upload ~= nil then
        logger:info("Uploading books")
        self.upload:uploadBooks(callback)
    end

    -- Then pull the shelves
    logger:info("Synchronizing shelves")
    self:synchronizeShelves(callback)

    -- And only afterwards, pull new books because our
    -- reading progress may change the books we sync down
    logger:info("Pulling books")
    self:pullBooks(callback)
    self:pullBatchBookProperties(callback)

    -- Clean up empty shelves
    self:removeEmptyShelves(callback)

    logger:info("Done synchronizing")
end

function GrimmorySynchronize:synchronizeBook(book_path, refresh_book, callback)
    self.book_properties_cache = {}
    if not self:checkForHealthyServer() then
        error("Cannot connect to valid server")
    end

    -- Get book ID
    local book_ok, book_id, grimmory_id = self.repository:upsertBook(book_path)

    if not book_ok or not book_id then
        error("Could not track book")
    end

    if refresh_book then
        if not grimmory_id then
            error("Book not associated to Grimmory")
        end

        local refresh_ok, refreshed_book_id = self:refreshBook(book_path, book_id, grimmory_id)

        if not refresh_ok or not refreshed_book_id then
            logger:err("Could not refresh book:", book_path, refreshed_book_id)
            error("Could not refresh book")
        end
    end

    if grimmory_id == nil then
        -- Try to find a grimmory ID for this book
        logger:info("Searching Grimmory for book:", book_path)

        local session_only
        grimmory_id, session_only = self:associateBook(book_path)
        if grimmory_id ~= nil then
            logger:info("Found book in Grimmory:", book_path)
            callback({
                state = "book-linked",
                book_id = book_id,
                book_path = book_path,
                grimmory_id = grimmory_id,
                session_only = session_only,
            })
        else
            logger:warn("Unable to locate book in Grimmory:", book_path)
        end
    end

    -- Push local annotation changes and pull back anything new
    self:synchronizeBookAnnotations(book_path, grimmory_id)

    -- First, tell Grimmory about all of our reading
    logger:info("Pushing pending book metadata:", book_path)
    self:pushBookMetadata(book_id, callback)

    callback({
        state = "book-push-metadata",
        book_id = book_id,
        pushed_books = 1,
        total_books = 1,
    })

    -- Then, try to get progress
    self:pullBookProgress(book_path, grimmory_id, book_id, false)
    self:pullBookProperties(book_path, book_id, grimmory_id, callback)

    logger:info("Done synchronizing book:", book_path)
end

return GrimmorySynchronize