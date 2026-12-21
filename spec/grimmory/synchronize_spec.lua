local assert = require 'luassert'
local spy = require 'luassert.spy'

package.path = "grimmory.koplugin/?.lua;" .. package.path

local fake_logger = {
    err = spy.new(function() end),
    warn = spy.new(function() end),
    info = spy.new(function() end),
    dbg = spy.new(function() end),
}

package.preload["grimmory/logger"] = function()
    return {
        new = function()
            return fake_logger
        end
    }
end

package.preload["readcollection"] = function()
    return {
        coll = {},
        coll_settings = {},
        write = function() end,
    }
end

local fake_files = {}
local fake_full_hashes = {}

package.preload["ffi/MD5"] = function()
    return {
        sum = function(path) return fake_full_hashes[path] or fake_files[path] or "" end,
        sumFile = function(path) return fake_full_hashes[path] or fake_files[path] or "" end,
    }
end

package.preload["ffi/util"] = function()
    return {
        realpath = function(path) return path end,
    }
end

package.preload["util"] = function()
    return {
        fileExists = function(path) return fake_files[path] ~= nil end,
        partialMD5 = function(path) return fake_files[path] end,
        getSafeFilename = function(filename) return filename end,
        getFileNameSuffix = function(path) return path:match("%.([^%.\\/]+)$") end,
        removeFile = function(path) fake_files[path] = nil return true end,
        makePath = function() return true end,
        findFiles = function(_, callback)
            for path in pairs(fake_files) do
                callback(path)
            end
        end,
    }
end

package.preload["gettext"] = function()
    return function(text) return text end
end

local GrimmorySynchronize = require("grimmory/synchronize")

---@return table
local function make_session(overrides)
    local session = {
        grimmory_id = 42,
        book_md5 = "md5",
        book_path = "/books/book.epub",
        start_time = 1000,
        end_time = 2000,
        start_page = 10,
        end_page = 20,
        page_count = 100,
        start_progress = 10,
        end_progress = 20,
        start_xpointer = nil,
        end_xpointer = nil,
    }

    for key, value in pairs(overrides or {}) do
        session[key] = value
    end

    return session
end

---@return GrimmorySynchronize
local function make_synchronize(sessions, api_overrides, settings_overrides)
    local settings = {
        data = {},
        write = function() return true end,
        getSyncReadingSessions = function() return true end,
        getSyncReadingProgress = function() return true end,
        getDownloadsBooks = function() return true end,
        getDownloadRemoveBooks = function() return false end,
        getSessionThresholdSeconds = function() return 30 end,
        getSessionThresholdPages = function() return 0 end,
    }

    for key, value in pairs(settings_overrides or {}) do
        settings[key] = value
    end

    local api = {
        getBookProperties = spy.new(function() return true, {} end),
        recordSession = spy.new(function() return true, nil, 202 end),
        hasRecordedSession = spy.new(function() return true, false end),
    }

    for key, value in pairs(api_overrides or {}) do
        api[key] = value
    end

    local repository = {
        getUnlinkedBooks = spy.new(function() return true, {} end),
        getPendingSessions = function() return sessions end,
        updateBookSyncTimestamp = spy.new(function() end),
        getReadingProgress = spy.new(function()
            return true, {
                book_path = "/books/book.epub",
                book_md5 = "md5",
                end_time = 2000,
                end_progress = 20,
            }
        end),
        getBookSyncTimestamp = spy.new(function() return true, nil end),
        findBookById = spy.new(function()
            return true, {
                id = 1,
                book_path = "/books/book.epub",
                book_md5 = "md5",
                grimmory_id = 42,
            }
        end),
    }

    local reading_annotations = {
        resolveXPointersToCFI = spy.new(function() return {} end),
    }

    local reading_progress_manager = {
        getRemoteProgressForBook = spy.new(function()
            return nil, nil, { end_time = 1000 }
        end),
        applyProgress = spy.new(function() end),
        pushRemoteProgress = spy.new(function() return true end),
    }

    return GrimmorySynchronize:new({
        settings = settings,
        api = api,
        repository = repository,
        reading_annotations = reading_annotations,
        reading_progress_manager = reading_progress_manager,
    })
end

local function make_link_synchronize(books, remote_books)
    fake_files = {}
    fake_full_hashes = {}
    for _, book in ipairs(books) do
        fake_files[book.book_path] = book.book_md5
    end

    local synchronize = make_synchronize({}, nil, {
        getSyncReadingProgress = function() return false end,
        getSyncAnnotations = function() return false end,
        getDownloadDirectory = function() return "/downloads" end,
    })
    local repository = synchronize.repository
    repository.getUnlinkedBooks = spy.new(function(_, with_events)
        local results = {}
        for _, book in ipairs(books) do
            if not book.grimmory_id and (not with_events or book.has_events) then
                table.insert(results, book)
            end
        end
        return true, results
    end)
    repository.upsertBook = spy.new(function(_, path, grimmory_id)
        for _, book in ipairs(books) do
            if book.book_path == path then
                book.grimmory_id = grimmory_id
                return true, book.id, grimmory_id
            end
        end
        error("Unexpected book path")
    end)
    repository.linkBook = spy.new(function(_, book_id, grimmory_id)
        for _, book in ipairs(books) do
            if book.id == book_id then
                book.grimmory_id = grimmory_id
                return true
            end
        end
        error("Unexpected book ID")
    end)
    repository.getBooksPendingSync = function()
        local results = {}
        for _, book in ipairs(books) do
            if book.grimmory_id and book.has_events then
                table.insert(results, book.id)
            end
        end
        return results
    end
    repository.getPendingSessions = function(_, book_id)
        for _, book in ipairs(books) do
            if book.id == book_id then
                return { make_session({ book_path = book.book_path, grimmory_id = book.grimmory_id }) }
            end
        end
        return {}
    end
    repository.findBooksByGrimmoryId = function(_, grimmory_id)
        local results = {}
        for _, book in ipairs(books) do
            if book.grimmory_id == grimmory_id then
                table.insert(results, book)
            end
        end
        return true, results
    end
    synchronize.api.getBooks = spy.new(function()
        local index = 0
        return function()
            index = index + 1
            return (remote_books or {})[index]
        end
    end)
    synchronize.doc_metadata = {
        getIdentifiers = spy.new(function(_, path)
            for _, book in ipairs(books) do
                if book.book_path == path then
                    if book.catalog_id then
                        return { isbn13 = tostring(book.catalog_id) }
                    end

                    return {}
                end
            end

            return {}
        end),
        isBook = spy.new(function(_, path, remote_book)
            for _, book in ipairs(books) do
                if book.book_path == path then
                    return book.catalog_id == remote_book.id
                end
            end
            return false
        end),
    }
    return synchronize
end

---@return GrimmorySynchronize
local function make_annotation_synchronize(local_annotations, modified_ids, api_overrides, settings_overrides)
    local settings = {
        data = {},
        write = function() return true end,
        getSyncAnnotations = function() return true end,
    }

    for key, value in pairs(settings_overrides or {}) do
        settings[key] = value
    end

    local api = {
        createAnnotation = spy.new(function() return true, {} end),
        updateAnnotation = spy.new(function() return true end),
        deleteAnnotation = spy.new(function() return true end),
        getAnnotations = spy.new(function() return true, {} end),
    }

    for key, value in pairs(api_overrides or {}) do
        api[key] = value
    end

    local doc_metadata = {
        getModifiedGrimmoryAnnotations = function() return modified_ids or {} end,
        removeModifiedGrimmoryAnnotation = spy.new(function() end),
    }

    local reading_annotations = {
        getAnnotations = function() return local_annotations or {} end,
        applyAnnotations = spy.new(function() end),
    }

    return GrimmorySynchronize:new({
        settings = settings,
        api = api,
        doc_metadata = doc_metadata,
        reading_annotations = reading_annotations,
    })
end

describe("GrimmorySynchronize", function()
    describe("pullBookProgress", function()
        it("preserves newer local events after a failed push", function()
            fake_files = { ["/books/book.epub"] = "partial" }
            local synchronize = make_synchronize({})
            synchronize.settings.data.newly_verified_links = {
                ["1"] = {
                    book_path = "/books/book.epub",
                    book_md5 = "partial",
                    grimmory_id = 42,
                },
            }
            synchronize.verifyRemoteBookFile = function() return true end
            synchronize.reading_progress_manager.getRemoteProgressForBook = spy.new(function()
                return nil, nil, { end_time = 1000, book_path = "/books/book.epub" }
            end)
            synchronize.reading_progress_manager.getLocalProgressForBook = function()
                return { end_time = 2000 }
            end
            synchronize.reading_progress_manager.applyProgress = spy.new(function() end)

            synchronize:pullBookProgress("/books/book.epub", 42, 1, true)

            assert.spy(synchronize.reading_progress_manager.applyProgress).was_not.called()
        end)

        it("preserves a reused book sidecar when its timestamp is unknown", function()
            fake_files = { ["/books/book.epub"] = "partial" }
            local synchronize = make_synchronize({})
            synchronize.settings.data.newly_verified_links = {
                ["1"] = {
                    book_path = "/books/book.epub",
                    book_md5 = "partial",
                    grimmory_id = 42,
                },
            }
            synchronize.verifyRemoteBookFile = function() return true end
            synchronize.doc_metadata = {
                getDocSettings = function()
                    return {
                        readSetting = function(_, key)
                            if key == "percent_finished" then return 0.6 end
                        end,
                    }
                end,
            }

            synchronize:pullBookProgress("/books/book.epub", 42, 1, true)

            assert.spy(synchronize.reading_progress_manager.getRemoteProgressForBook).was_not.called()
            assert.spy(synchronize.reading_progress_manager.applyProgress).was_not.called()
        end)

        it("does not pull progress when local repository state cannot be read", function()
            fake_files = { ["/books/book.epub"] = "partial" }
            local synchronize = make_synchronize({})
            synchronize.repository.getReadingProgress = spy.new(function()
                return false, nil
            end)
            synchronize.reading_progress_manager.getRemoteProgressForBook = spy.new(function()
                return nil, nil, { end_time = 1000 }
            end)

            synchronize:pullBookProgress("/books/book.epub", 42, 1, true)

            assert.spy(synchronize.repository.getReadingProgress).was.called_with(synchronize.repository, 1)
            assert.spy(synchronize.reading_progress_manager.getRemoteProgressForBook).was_not.called()
            assert.spy(synchronize.reading_progress_manager.applyProgress).was_not.called()
        end)

        it("preserves a reused book with newer local repository events", function()
            fake_files = { ["/books/book.epub"] = "partial" }
            local synchronize = make_synchronize({})
            synchronize.repository.getReadingProgress = spy.new(function()
                return true, { end_time = 2000 }
            end)
            synchronize.reading_progress_manager.getRemoteProgressForBook = spy.new(function()
                return nil, nil, { end_time = 1000 }
            end)

            synchronize:pullBookProgress("/books/book.epub", 42, 1, true)

            assert.spy(synchronize.reading_progress_manager.applyProgress).was_not.called()
        end)
    end)

    describe("pushBookProgress", function()
        it("does not push progress for a session-only link", function()
            local synchronize = make_synchronize({})
            synchronize.settings.data.session_only_links = {
                ["1"] = { book_path = "/books/book.epub", book_md5 = "md5" },
            }

            synchronize:pushBookProgress(1, function() end)

            assert.spy(synchronize.repository.getReadingProgress).was_not.called()
            assert.spy(synchronize.reading_progress_manager.pushRemoteProgress).was_not.called()
        end)

        it("rechecks a newly verified link when remote progress is newer across syncs", function()
            local synchronize = make_synchronize({})
            synchronize.settings.data.newly_verified_links = {
                ["1"] = {
                    book_path = "/books/book.epub",
                    book_md5 = "md5",
                    grimmory_id = 42,
                },
            }
            synchronize.verifyRemoteBookFile = function() return true end
            synchronize.reading_progress_manager.getRemoteProgressForBook = spy.new(function()
                return nil, nil, { end_time = 3000 }
            end)

            synchronize:pushBookProgress(1, function() end)
            synchronize:pushBookProgress(1, function() end)

            assert.spy(synchronize.reading_progress_manager.pushRemoteProgress).was_not.called()
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was_not.called()
            assert.is_not_nil(synchronize.settings.data.newly_verified_links["1"])
            assert.spy(synchronize.reading_progress_manager.getRemoteProgressForBook).was.called(2)
        end)

        it("does not advance progress state when a verified-link push fails", function()
            local synchronize = make_synchronize({})
            synchronize.settings.data.newly_verified_links = {
                ["1"] = {
                    book_path = "/books/book.epub",
                    book_md5 = "md5",
                    grimmory_id = 42,
                },
            }
            synchronize.verifyRemoteBookFile = function() return true end
            synchronize.reading_progress_manager.getRemoteProgressForBook = function()
                return nil, nil, { end_time = 1000 }
            end
            synchronize.reading_progress_manager.pushRemoteProgress = spy.new(function() return false end)

            synchronize:pushBookProgress(1, function() end)

            assert.spy(synchronize.repository.updateBookSyncTimestamp).was_not.called()
            assert.is_not_nil(synchronize.settings.data.newly_verified_links["1"])
        end)

        it("reports an inconclusive remote progress lookup without clearing verification", function()
            fake_files = { ["/books/book.epub"] = "verified-content" }
            local synchronize = make_synchronize({})
            synchronize.settings.data.newly_verified_links = {
                ["1"] = {
                    book_path = "/books/book.epub",
                    book_md5 = "verified-content",
                    grimmory_id = 42,
                },
            }
            synchronize.verifyRemoteBookFile = function() return true end
            synchronize.reading_progress_manager.getRemoteProgressForBook = function()
                return nil, nil, nil
            end
            local events = {}

            synchronize:pushBookProgress(1, function(event)
                table.insert(events, event)
            end)

            assert.are.equal(1, #events)
            assert.are.equal("progress-inconclusive", events[1].state)
            assert.is_true(events[1].session_only)
            assert.are.equal("remote-hash-or-progress-unavailable", events[1].reason)
            assert.is_not_nil(synchronize.settings.data.newly_verified_links["1"])
            assert.spy(synchronize.reading_progress_manager.pushRemoteProgress).was_not.called()
        end)

        it("preserves established-book push behavior when no remote progress exists", function()
            local synchronize = make_synchronize({})
            synchronize.reading_progress_manager.getRemoteProgressForBook = spy.new(function()
                return nil, nil, nil
            end)

            synchronize:pushBookProgress(1, function() end)

            assert.spy(synchronize.reading_progress_manager.getRemoteProgressForBook).was_not.called()
            assert.spy(synchronize.reading_progress_manager.pushRemoteProgress).was.called(1)
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was.called_with(
                synchronize.repository, 1, "progress", 2000
            )
        end)
    end)

    describe("pushBookAnnotations", function()
        it("updates annotations that were modified locally", function()
            local synchronize = make_annotation_synchronize(
                { { id = 27, cfi = "cfi", text = "text", color = "#4ADE80", style = "underline", note = "note" } },
                { 27 },
                {
                    getAnnotations = spy.new(function()
                        return true, { { id = 27, cfi = "cfi", text = "text" } }
                    end),
                }
            )

            synchronize:pushBookAnnotations("/books/book.epub", 1)

            assert.spy(synchronize.api.updateAnnotation).was.called_with(
                synchronize.api, 27, "#4ADE80", "underline", "note"
            )
            assert.spy(synchronize.api.deleteAnnotation).was_not.called()
            assert.spy(synchronize.api.createAnnotation).was_not.called()
            assert.spy(synchronize.doc_metadata.removeModifiedGrimmoryAnnotation).was.called_with(
                synchronize.doc_metadata, "/books/book.epub", 27
            )
        end)

        it("keeps the modification flag when the update fails", function()
            local synchronize = make_annotation_synchronize(
                { { id = 27, cfi = "cfi", text = "text" } },
                { 27 },
                {
                    getAnnotations = spy.new(function()
                        return true, { { id = 27, cfi = "cfi", text = "text" } }
                    end),
                    updateAnnotation = spy.new(function() return false end),
                }
            )

            synchronize:pushBookAnnotations("/books/book.epub", 1)

            assert.spy(synchronize.doc_metadata.removeModifiedGrimmoryAnnotation).was_not.called()
        end)

        it("recreates annotations whose position changed, as the server cannot update it", function()
            local calls = {}

            local synchronize = make_annotation_synchronize(
                { { id = 27, cfi = "new-cfi", text = "text" } },
                { 27 },
                {
                    getAnnotations = spy.new(function()
                        return true, { { id = 27, cfi = "old-cfi", text = "text" } }
                    end),
                    createAnnotation = spy.new(function()
                        table.insert(calls, "create")
                        return true, {}
                    end),
                    deleteAnnotation = spy.new(function()
                        table.insert(calls, "delete")
                        return true
                    end),
                }
            )

            synchronize:pushBookAnnotations("/books/book.epub", 1)

            assert.spy(synchronize.api.updateAnnotation).was_not.called()
            assert.spy(synchronize.api.deleteAnnotation).was.called_with(synchronize.api, 27)
            assert.spy(synchronize.api.createAnnotation).was.called(1)
            assert.are.same({ "create", "delete" }, calls)
        end)

        it("keeps a moved annotation on the server when its replacement fails", function()
            local synchronize = make_annotation_synchronize(
                { { id = 27, cfi = "new-cfi", text = "text" } },
                { 27 },
                {
                    getAnnotations = spy.new(function()
                        return true, { { id = 27, cfi = "old-cfi", text = "text" } }
                    end),
                    createAnnotation = spy.new(function() return false, "boom" end),
                }
            )

            synchronize:pushBookAnnotations("/books/book.epub", 1)

            -- Dropping the old copy here would leave the highlight
            -- nowhere: gone from the server and dropped locally by the
            -- next pull.
            assert.spy(synchronize.api.deleteAnnotation).was_not.called()
            assert.spy(synchronize.doc_metadata.removeModifiedGrimmoryAnnotation).was_not.called()
        end)

        it("deletes annotations that were removed locally", function()
            local synchronize = make_annotation_synchronize({}, { 27 })

            synchronize:pushBookAnnotations("/books/book.epub", 1)

            assert.spy(synchronize.api.deleteAnnotation).was.called_with(synchronize.api, 27)
            assert.spy(synchronize.api.updateAnnotation).was_not.called()
            assert.spy(synchronize.doc_metadata.removeModifiedGrimmoryAnnotation).was.called_with(
                synchronize.doc_metadata, "/books/book.epub", 27
            )
        end)

        it("creates annotations that have no Grimmory ID", function()
            local synchronize = make_annotation_synchronize(
                { { cfi = "cfi", chapter = "chapter", text = "text", color = "#FFC107", style = "highlight" } }
            )

            synchronize:pushBookAnnotations("/books/book.epub", 7)

            assert.spy(synchronize.api.createAnnotation).was.called_with(
                synchronize.api, 7, "cfi", "chapter", "text", "#FFC107", "highlight", nil
            )
        end)
    end)

    describe("synchronizeBookAnnotations", function()
        it("pushes and pulls annotations", function()
            local synchronize = make_annotation_synchronize({})

            synchronize:synchronizeBookAnnotations("/books/book.epub", 7)

            assert.spy(synchronize.api.getAnnotations).was.called_with(synchronize.api, 7)
            assert.spy(synchronize.reading_annotations.applyAnnotations).was.called(1)
        end)

        it("does nothing when annotation sync is disabled", function()
            local synchronize = make_annotation_synchronize(
                {},
                { 27 },
                nil,
                { getSyncAnnotations = function() return false end }
            )

            synchronize:synchronizeBookAnnotations("/books/book.epub", 7)

            assert.spy(synchronize.api.getAnnotations).was_not.called()
            assert.spy(synchronize.api.deleteAnnotation).was_not.called()
            assert.spy(synchronize.reading_annotations.applyAnnotations).was_not.called()
        end)

        it("does nothing when the book is not associated with Grimmory", function()
            local synchronize = make_annotation_synchronize({})

            synchronize:synchronizeBookAnnotations("/books/book.epub", nil)

            assert.spy(synchronize.api.getAnnotations).was_not.called()
            assert.spy(synchronize.reading_annotations.applyAnnotations).was_not.called()
        end)
    end)

    describe("pushBookSessions", function()
        it("reports an unlinked book once and keeps all its sessions pending", function()
            local first = make_session({ end_time = 1010 })
            local second = make_session({ start_time = 3000, end_time = 4000 })
            first.grimmory_id = nil
            second.grimmory_id = nil
            local synchronize = make_synchronize({ first, second })
            local callback = spy.new(function() end)

            synchronize:pushBookSessions(1, callback)

            assert.spy(callback).was.called(1)
            assert.spy(callback).was.called_with({
                state = "session-unlinked",
                bookPath = "/books/book.epub",
            })
            assert.spy(synchronize.api.recordSession).was_not.called()
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was_not.called()
        end)

        it("sends the book type derived from the book path", function()
            local synchronize = make_synchronize({
                make_session({ book_path = "/books/comic.cbz" })
            })

            synchronize:pushBookSessions(1, function() end)

            assert.spy(synchronize.api.recordSession).was.called_with(
                synchronize.api,
                42, 1000, 2000, 10, 20, "10", "20", "CBX"
            )
        end)

        it("omits the book type for unknown extensions", function()
            local synchronize = make_synchronize({
                make_session({ book_path = "/books/book.txt" })
            })

            synchronize:pushBookSessions(1, function() end)

            assert.spy(synchronize.api.recordSession).was.called_with(
                synchronize.api,
                42, 1000, 2000, 10, 20, "10", "20", nil
            )
        end)

        it("sends page numbers as locations for reflowable books", function()
            -- Grimmory only renders locations it recognises as pages, so
            -- a CFI would be stored and then shown as "-".
            local synchronize = make_synchronize({
                make_session({
                    start_xpointer = "/body/DocFragment[1]/p[1]",
                    end_xpointer = "/body/DocFragment[2]/p[3]",
                })
            })

            synchronize:pushBookSessions(1, function() end)

            assert.spy(synchronize.api.recordSession).was.called_with(
                synchronize.api,
                42, 1000, 2000, 10, 20, "10", "20", "EPUB"
            )
            assert.spy(synchronize.reading_annotations.resolveXPointersToCFI).was_not.called()
        end)

        it("omits locations when the pages are unknown", function()
            local synchronize = make_synchronize({
                make_session({ start_page = 0, end_page = 0 })
            })

            synchronize:pushBookSessions(1, function() end)

            assert.spy(synchronize.api.recordSession).was.called_with(
                synchronize.api,
                42, 1000, 2000, 10, 20, nil, nil, "EPUB"
            )
        end)

        it("advances the watermark for sessions below the time threshold", function()
            local synchronize = make_synchronize(
                { make_session({ start_time = 1000, end_time = 1010 }) },
                nil,
                { getSessionThresholdSeconds = function() return 30 end }
            )

            local states = {}
            synchronize:pushBookSessions(1, function(progress)
                table.insert(states, progress.state)
            end)

            assert.are.same({ "session-skip" }, states)
            assert.spy(synchronize.api.recordSession).was_not.called()
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was.called_with(
                synchronize.repository, 1, "sessions", 1010
            )
        end)

        it("advances the watermark for sessions below the page threshold", function()
            local synchronize = make_synchronize(
                { make_session({ start_page = 10, end_page = 10 }) },
                nil,
                { getSessionThresholdPages = function() return 5 end }
            )

            local states = {}
            synchronize:pushBookSessions(1, function(progress)
                table.insert(states, progress.state)
            end)

            assert.are.same({ "session-skip" }, states)
            assert.spy(synchronize.api.recordSession).was_not.called()
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was.called_with(
                synchronize.repository, 1, "sessions", 2000
            )
        end)

        it("treats an ambiguous failure as recorded when the session exists remotely", function()
            local synchronize = make_synchronize(
                { make_session() },
                {
                    recordSession = spy.new(function() return false, "timeout", 0 end),
                    hasRecordedSession = spy.new(function() return true, true end),
                }
            )

            local states = {}
            synchronize:pushBookSessions(1, function(progress)
                table.insert(states, progress.state)
            end)

            assert.are.same({ "session-recorded" }, states)
            assert.spy(synchronize.api.hasRecordedSession).was.called_with(
                synchronize.api, 42, 1000, 1000
            )
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was.called_with(
                synchronize.repository, 1, "sessions", 2000
            )
        end)

        it("reports an error when an ambiguous failure was not recorded remotely", function()
            local synchronize = make_synchronize(
                { make_session() },
                {
                    recordSession = spy.new(function() return false, "timeout", 0 end),
                    hasRecordedSession = spy.new(function() return true, false end),
                }
            )

            local states = {}
            synchronize:pushBookSessions(1, function(progress)
                table.insert(states, progress.state)
            end)

            assert.are.same({ "session-error" }, states)
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was_not.called()
        end)

        it("does not verify failures that returned a HTTP status", function()
            local synchronize = make_synchronize(
                { make_session() },
                {
                    recordSession = spy.new(function() return false, "bad request", 400 end),
                }
            )

            local states = {}
            synchronize:pushBookSessions(1, function(progress)
                table.insert(states, progress.state)
            end)

            assert.are.same({ "session-error" }, states)
            assert.spy(synchronize.api.hasRecordedSession).was_not.called()
        end)

        it("stops at the first failing session so it can be retried later", function()
            local synchronize = make_synchronize(
                {
                    make_session({ end_time = 2000 }),
                    make_session({ start_time = 3000, end_time = 4000 }),
                },
                {
                    recordSession = spy.new(function() return false, "bad request", 500 end),
                }
            )

            local states = {}
            synchronize:pushBookSessions(1, function(progress)
                table.insert(states, progress.state)
            end)

            assert.are.same({ "session-error" }, states)
            assert.spy(synchronize.api.recordSession).was.called(1)
        end)

        it("does nothing when session sync is disabled", function()
            local synchronize = make_synchronize(
                { make_session() },
                nil,
                { getSyncReadingSessions = function() return false end }
            )

            synchronize:pushBookSessions(1, function() end)

            assert.spy(synchronize.api.recordSession).was_not.called()
        end)
    end)

    describe("automatic book linking", function()
        it("streams the catalog once and stops as soon as every book is linked", function()
            local books = {
                { id = 1, book_path = "/a.epub", book_md5 = "a", catalog_id = 10, has_events = true },
                { id = 2, book_path = "/b.epub", book_md5 = "b", catalog_id = 20, has_events = true },
            }
            local synchronize = make_link_synchronize(books)
            local iterator_calls = 0
            synchronize.api.getBooks = spy.new(function()
                return function()
                    iterator_calls = iterator_calls + 1
                    assert.is_true(iterator_calls <= 2)
                    return {
                        id = iterator_calls * 10,
                        metadata = { isbn13 = tostring(iterator_calls * 10) },
                    }
                end
            end)
            local events = {}

            synchronize:associateUnlinkedBooks(function(event) table.insert(events, event) end)

            assert.spy(synchronize.api.getBooks).was.called(1)
            assert.spy(synchronize.doc_metadata.getIdentifiers).was.called(2)
            assert.are.equal(2, iterator_calls)
            assert.are.equal(10, books[1].grimmory_id)
            assert.are.equal(20, books[2].grimmory_id)
            assert.are.same({
                {
                    state = "book-linked",
                    book_id = 1,
                    book_path = "/a.epub",
                    grimmory_id = 10,
                    session_only = true,
                },
                {
                    state = "book-linked",
                    book_id = 2,
                    book_path = "/b.epub",
                    grimmory_id = 20,
                    session_only = true,
                },
            }, events)
        end)

        it("syncs newly linked history using its existing book ID even with an older path spelling", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/books/../book.epub", book_md5 = "a", catalog_id = 10, has_events = true },
            }, { { id = 10, metadata = { isbn13 = "10" } } })

            synchronize:pushAllPendingBookMetadata(function() end)

            assert.spy(synchronize.repository.linkBook).was.called_with(synchronize.repository, 1, 10)
            assert.spy(synchronize.repository.upsertBook).was_not.called()
            assert.spy(synchronize.api.recordSession).was.called_with(
                synchronize.api, 10, 1000, 2000, 10, 20, "10", "20", "EPUB"
            )
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was.called_with(
                synchronize.repository, 1, "sessions", 2000
            )
        end)

        it("reports unmatched, missing and changed books without consuming their history", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/unknown.epub", book_md5 = "a", has_events = true },
                { id = 2, book_path = "/missing.epub", book_md5 = "b", catalog_id = 10, has_events = true },
                { id = 3, book_path = "/changed.epub", book_md5 = "c", catalog_id = 10, has_events = true },
            }, { { id = 10 } })
            fake_files["/missing.epub"] = nil
            fake_files["/changed.epub"] = "replacement"
            local events = {}

            synchronize:associateUnlinkedBooks(function(event) table.insert(events, event) end)

            assert.are.same({
                { state = "session-unlinked", bookPath = "/missing.epub" },
                { state = "session-unlinked", bookPath = "/changed.epub" },
                { state = "session-unlinked", bookPath = "/unknown.epub" },
            }, events)
            assert.spy(synchronize.repository.upsertBook).was_not.called()
            assert.spy(synchronize.repository.linkBook).was_not.called()
            assert.spy(synchronize.repository.updateBookSyncTimestamp).was_not.called()
            assert.spy(synchronize.doc_metadata.getIdentifiers).was.called(1)
        end)

        it("does not fetch the catalog when no unlinked books have reading activity", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/book.epub", book_md5 = "a" },
            })

            synchronize:associateUnlinkedBooks(function() error("Unexpected progress") end)

            assert.spy(synchronize.api.getBooks).was_not.called()
        end)

        it("does not fetch the catalog for books without usable identifiers", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/book.epub", book_md5 = "a", has_events = true },
            })
            local events = {}

            synchronize:associateUnlinkedBooks(function(event) table.insert(events, event) end)

            assert.spy(synchronize.api.getBooks).was_not.called()
            assert.are.same({ { state = "session-unlinked", bookPath = "/book.epub" } }, events)
        end)

        it("preserves first-available ISBN matching semantics", function()
            local books = {
                { id = 1, book_path = "/book.epub", book_md5 = "a", has_events = true },
            }
            local synchronize = make_link_synchronize(books, {
                { id = 10, metadata = { isbn10 = "second-isbn", isbn13 = "different-isbn" } },
            })
            synchronize.doc_metadata.getIdentifiers = function()
                return {
                    isbn13 = "first-isbn",
                    isbn10 = "second-isbn",
                }
            end
            local events = {}

            synchronize:associateUnlinkedBooks(function(event) table.insert(events, event) end)

            assert.is_nil(books[1].grimmory_id)
            assert.are.same({ { state = "session-unlinked", bookPath = "/book.epub" } }, events)
        end)

        it("keeps cross-format ISBN matches for session attribution", function()
            local books = {
                { id = 1, book_path = "/local/book.azw3", book_md5 = "a", catalog_id = 10, has_events = true },
            }
            local synchronize = make_link_synchronize(books, {
                {
                    id = 10,
                    metadata = { isbn13 = "10" },
                    primary_file = { filename = "book.epub" },
                },
            })
            local events = {}

            synchronize:associateUnlinkedBooks(function(event) table.insert(events, event) end)

            assert.are.equal(10, books[1].grimmory_id)
            assert.are.same("book-linked", events[1].state)
            assert.is_true(events[1].session_only)
        end)

        it("does not link until the session-only marker was persisted", function()
            local books = {
                { id = 1, book_path = "/book.epub", book_md5 = "a", catalog_id = 10, has_events = true },
            }
            local synchronize = make_link_synchronize(books, {
                { id = 10, metadata = { isbn13 = "10" } },
            })
            synchronize.settings.write = function() return false end
            local events = {}

            synchronize:associateUnlinkedBooks(function(event) table.insert(events, event) end)

            assert.spy(synchronize.repository.linkBook).was_not.called()
            assert.is_nil(books[1].grimmory_id)
            assert.are.equal("book-link-error", events[1].state)
        end)

        it("reports failed associations instead of claiming the book was linked", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/book.epub", book_md5 = "a", catalog_id = 10, has_events = true },
            }, { { id = 10, metadata = { isbn13 = "10" } } })
            synchronize.repository.linkBook = function() return false end
            local events = {}

            synchronize:associateUnlinkedBooks(function(event) table.insert(events, event) end)

            assert.are.same({ { state = "book-link-error", book_path = "/book.epub" } }, events)
        end)

        it("keeps identifierless history unlinked while syncing linked books", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/unlinked.epub", book_md5 = "a", has_events = true },
                { id = 2, book_path = "/linked.epub", book_md5 = "b", grimmory_id = 20, has_events = true },
            })
            synchronize.api.getBooks = function()
                return function() error("Catalog unavailable") end
            end
            local states = {}

            synchronize:pushAllPendingBookMetadata(function(event) table.insert(states, event.state) end)

            assert.are.same({ "session-unlinked", "session-recorded", "push-book-metadata" }, states)
            assert.spy(synchronize.api.recordSession).was.called_with(
                synchronize.api, 20, 1000, 2000, 10, 20, "10", "20", "EPUB"
            )
        end)

        it("does not attempt automatic linking when session and progress sync are disabled", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/book.epub", book_md5 = "a", has_events = true },
            })
            synchronize.settings.getSyncReadingSessions = function() return false end

            synchronize:pushAllPendingBookMetadata(function() end)

            assert.spy(synchronize.repository.getUnlinkedBooks).was_not.called()
            assert.spy(synchronize.api.getBooks).was_not.called()
        end)
    end)

    describe("reusing local books", function()
        it("keeps batch downloads inside their requested shelf folder", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/downloads/Other/book.epub", book_md5 = "a", catalog_id = 10 },
            })
            synchronize.repository.findBooksByGrimmoryId = function()
                return true, {
                    { id = 1, book_path = "/downloads/Other/book.epub", book_md5 = "a" },
                }
            end

            local path = synchronize:getBookDownloadPath({
                id = 10,
                primary_file = { filename = "book.epub" },
                metadata = { isbn13 = "10" },
            }, nil, "/downloads/Selected")

            assert.are.equal("/downloads/Selected/book.epub", path)
        end)

        it("verifies new file associations by comparing full bytes from the book ID", function()
            fake_files = { ["/local/book.epub"] = "same-bytes" }
            local synchronize = make_synchronize({})
            synchronize.downloadBook = spy.new(function(_, grimmory_id, path)
                assert.are.equal(10, grimmory_id)
                fake_files[path] = "same-bytes"
                return true
            end)

            assert.is_true(synchronize:verifyRemoteBookFile("/local/book.epub", 10))
            assert.is_true(synchronize:verifyRemoteBookFile("/local/book.epub", 10))
            assert.spy(synchronize.downloadBook).was.called(1)

            synchronize.downloadBook = function(_, _, path)
                fake_files[path] = "different-bytes"
                return true
            end
            assert.is_false(synchronize:verifyRemoteBookFile("/local/book.epub", 11))
            assert.is_nil(fake_files["/local/book.epub.grimmory-verify.tmp"])
        end)

        it("reuses and links a differently named local book without downloading it", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/opds/renamed.epub", book_md5 = "a", catalog_id = 10 },
            })
            synchronize.downloadBook = spy.new(function() error("Unexpected download") end)
            synchronize.associateWithShelves = function() end
            synchronize.pullBookProgress = function() end

            assert.are.equal(
                "/opds/renamed.epub",
                synchronize:getBookDownloadPath({
                    id = 10,
                    primary_file = { filename = "remote.epub" },
                    metadata = { isbn13 = "10" },
                })
            )

            local path, downloaded = synchronize:pullBook({
                id = 10,
                primary_file = { filename = "remote.epub" },
                metadata = { isbn13 = "10" },
            })

            assert.are.equal("/opds/renamed.epub", path)
            assert.is_false(downloaded)
            assert.spy(synchronize.downloadBook).was_not.called()
            assert.spy(synchronize.repository.upsertBook).was.called_with(
                synchronize.repository, "/opds/renamed.epub", nil
            )
            assert.is_true(synchronize:isSessionOnlyLink(nil, "/opds/renamed.epub"))
        end)

        it("ignores missing, changed and nonmatching files when selecting a download path", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/missing.epub", book_md5 = "a", catalog_id = 10 },
                { id = 2, book_path = "/changed.epub", book_md5 = "b", catalog_id = 10 },
                { id = 3, book_path = "/other.epub", book_md5 = "c", catalog_id = 20 },
            })
            fake_files["/missing.epub"] = nil
            fake_files["/changed.epub"] = "replacement"

            local path = synchronize:getBookDownloadPath({
                id = 10, primary_file = { filename = "remote.epub" },
            })

            assert.are.equal("/downloads/remote.epub", path)
            assert.spy(synchronize.doc_metadata.getIdentifiers).was.called(1)
        end)

        it("does not reuse a matching identifier when the file formats differ", function()
            local synchronize = make_link_synchronize({
                { id = 1, book_path = "/opds/renamed.azw3", book_md5 = "a", catalog_id = 10 },
            })

            local path = synchronize:getBookDownloadPath({
                id = 10,
                primary_file = { filename = "remote.epub" },
                metadata = { isbn13 = "10" },
            })

            assert.are.equal("/downloads/remote.epub", path)
        end)

        it("persists managed ownership only for unchanged plugin downloads", function()
            fake_files = { ["/downloads/book.epub"] = "partial" }
            fake_full_hashes = { ["/downloads/book.epub"] = "full" }
            local synchronize = make_synchronize({}, nil, {
                data = {},
                write = function() return true end,
            })

            assert.is_true(synchronize:markManagedDownload("/downloads/book.epub", 10, nil, nil, true))
            assert.is_true(synchronize:isManagedDownload("/downloads/book.epub"))
            assert.is_true(synchronize:isBatchManagedDownload("/downloads/book.epub"))
            assert.is_true(synchronize:markManagedDownload("/downloads/book.epub", 10))
            assert.is_true(synchronize:isBatchManagedDownload("/downloads/book.epub"))

            fake_full_hashes["/downloads/book.epub"] = "changed-full-hash"
            assert.is_false(synchronize:isManagedDownload("/downloads/book.epub"))
            assert.is_nil(synchronize.settings.data.managed_downloads["/downloads/book.epub"])
        end)

        it("keeps session-only markers path-specific across restart state", function()
            fake_files = {
                ["/opds/book.epub"] = "same-content",
                ["/downloads/copy.epub"] = "same-content",
            }
            local persisted_data = {}
            local settings = {
                data = persisted_data,
                write = function() return true end,
            }
            local synchronize = GrimmorySynchronize:new({ settings = settings })

            assert.is_true(synchronize:markSessionOnlyPath("/opds/book.epub", nil, 10))

            local restarted = GrimmorySynchronize:new({
                settings = { data = persisted_data, write = function() return true end },
            })
            assert.is_true(restarted:isSessionOnlyLink(nil, "/opds/book.epub"))
            assert.is_false(restarted:isSessionOnlyLink(nil, "/downloads/copy.epub"))
        end)

        it("clears stale session-only markers when the same row and path are verified", function()
            fake_files = { ["/downloads/book.epub"] = "verified-content" }
            local synchronize = make_synchronize({})
            synchronize.settings.data.session_only_links = {
                ["1"] = {
                    book_path = "/downloads/book.epub",
                    book_md5 = "sideloaded-content",
                },
                ["2"] = {
                    book_path = "/elsewhere/book.epub",
                    book_md5 = "verified-content",
                },
            }
            synchronize.settings.data.session_only_paths = {
                ["/downloads/book.epub\nsideloaded-content"] = {
                    book_path = "/downloads/book.epub",
                    book_md5 = "sideloaded-content",
                },
                ["/elsewhere/book.epub\nverified-content"] = {
                    book_path = "/elsewhere/book.epub",
                    book_md5 = "verified-content",
                },
            }

            assert.is_true(synchronize:markNewlyVerifiedBook(
                1,
                "/downloads/book.epub",
                "verified-content",
                42
            ))

            assert.is_false(synchronize:isSessionOnlyLink(1, "/downloads/book.epub"))
            assert.is_nil(synchronize.settings.data.session_only_links["1"])
            assert.is_nil(synchronize.settings.data.session_only_paths[
                "/downloads/book.epub\nsideloaded-content"
            ])
            assert.is_not_nil(synchronize.settings.data.session_only_links["2"])
            assert.is_not_nil(synchronize.settings.data.session_only_paths[
                "/elsewhere/book.epub\nverified-content"
            ])
        end)

        it("does not pull progress or annotations for a persisted session-only link", function()
            fake_files = { ["/opds/book.epub"] = "hash" }
            local synchronize = make_annotation_synchronize({})
            assert.is_true(synchronize:markSessionOnlyBook(1, "/opds/book.epub", "hash"))
            synchronize.api.getBookProperties = spy.new(function() error("Unexpected book lookup") end)
            synchronize.settings.getSyncReadingProgress = function() return true end
            synchronize.reading_progress_manager = {
                getRemoteProgressForBook = spy.new(function() error("Unexpected progress lookup") end),
                applyProgress = spy.new(function() end),
            }

            synchronize:pullBookProgress("/opds/book.epub")
            synchronize:synchronizeBookAnnotations("/opds/book.epub", 10)
            assert.is_false(synchronize:pullBookProperties("/opds/book.epub", 1, 10))

            assert.spy(synchronize.api.getBookProperties).was_not.called()
            assert.spy(synchronize.reading_progress_manager.getRemoteProgressForBook).was_not.called()
            assert.spy(synchronize.api.getAnnotations).was_not.called()
            assert.spy(synchronize.reading_annotations.applyAnnotations).was_not.called()
        end)

        it("does not overwrite a colliding fallback path", function()
            local synchronize = make_link_synchronize({})
            fake_files["/downloads/downloaded-10.epub"] = "unrelated"
            fake_files["/downloads/remote.epub"] = "unrelated-primary"
            synchronize.settings.getDownloadDirectory = function() return "/downloads" end

            assert.has_error(function()
                synchronize:getBookDownloadPath({
                    id = 10,
                    primary_file = { filename = "remote.epub" },
                    metadata = { isbn13 = "10" },
                })
            end, "Download path already exists and could not be verified: /downloads/downloaded-10.epub")
        end)

        it("refuses to refresh a session-only link when remote format differs", function()
            fake_files = { ["/books/book.epub"] = "local" }
            local synchronize = make_synchronize({})
            synchronize.settings.data.session_only_links = {
                ["1"] = { book_path = "/books/book.epub", book_md5 = "local" },
            }
            synchronize.api.getBooks = function()
                local yielded = false
                return function()
                    if yielded then return nil end
                    yielded = true
                    return { id = 42, primary_file = { filename = "book.azw3" } }
                end
            end
            synchronize.downloadBook = spy.new(function() return true end)

            local ok = synchronize:refreshBook("/books/book.epub", 1, 42)

            assert.is_false(ok)
            assert.spy(synchronize.downloadBook).was_not.called()
            assert.are.equal("local", fake_files["/books/book.epub"])
        end)

        it("preserves a session-only file when same-format refresh bytes differ", function()
            fake_files = { ["/books/book.epub"] = "local" }
            local synchronize = make_synchronize({})
            synchronize.settings.data.session_only_links = {
                ["1"] = { book_path = "/books/book.epub", book_md5 = "local" },
            }
            synchronize.api.getBooks = function()
                local yielded = false
                return function()
                    if yielded then return nil end
                    yielded = true
                    return { id = 42, primary_file = { filename = "book.epub" } }
                end
            end
            synchronize.downloadBook = function(_, _, path)
                fake_files[path] = "remote"
                return true
            end

            local ok = synchronize:refreshBook("/books/book.epub", 1, 42)

            assert.is_false(ok)
            assert.are.equal("local", fake_files["/books/book.epub"])
            assert.is_nil(fake_files["/books/book.epub.tmp"])
        end)

        it("promotes an identical session-only refresh and retains timestamp protection", function()
            fake_files = { ["/books/book.epub"] = "verified-content" }
            local synchronize = make_synchronize({})
            synchronize.settings.data.session_only_links = {
                ["1"] = {
                    book_path = "/books/book.epub",
                    book_md5 = "old-content",
                },
            }
            synchronize.settings.data.session_only_paths = {
                ["/books/book.epub\nold-content"] = {
                    book_path = "/books/book.epub",
                    book_md5 = "old-content",
                    grimmory_id = 42,
                },
            }
            synchronize.api.getBooks = function()
                local yielded = false
                return function()
                    if yielded then return nil end
                    yielded = true
                    return { id = 42, primary_file = { filename = "book.epub" } }
                end
            end
            synchronize.downloadBook = function(_, _, path)
                fake_files[path] = "verified-content"
                return true
            end
            synchronize.verifyRemoteBookFile = function() return true end
            synchronize.reading_progress_manager.getRemoteProgressForBook = function()
                return nil, nil, { end_time = 3000 }
            end

            local ok = synchronize:refreshBook("/books/book.epub", 1, 42)

            assert.is_true(ok)
            assert.is_false(synchronize:isSessionOnlyLink(1, "/books/book.epub"))
            assert.is_true(synchronize:isNewlyVerifiedBook(1, "/books/book.epub", 42))
            assert.is_nil(synchronize.settings.data.session_only_paths[
                "/books/book.epub\nold-content"
            ])

            synchronize:pushBookProgress(1, function() end)

            assert.spy(synchronize.reading_progress_manager.pushRemoteProgress).was_not.called()
            assert.is_not_nil(synchronize.settings.data.newly_verified_links["1"])
        end)

        it("never cleans an unmarked sideloaded file", function()
            fake_files = { ["/downloads/sideloaded.epub"] = "local" }
            local synchronize = make_synchronize({}, nil, {
                getDownloadDirectory = function() return "/downloads" end,
            })
            synchronize.settings.getDownloadRemoveBooks = function() return true end
            synchronize.removeBook = spy.new(function() end)
            local util_module = require("util")
            util_module.findFiles = function(_, callback)
                callback("/downloads/sideloaded.epub")
            end
            synchronize.api.getBooks = function()
                return function() return nil end
            end

            synchronize:pullBooks(function() end)

            assert.spy(synchronize.removeBook).was_not.called()
        end)

        it("does not clean batch copies during regular shelf cleanup", function()
            local path = "/downloads/Shelf/book.epub"
            fake_files = { [path] = "partial" }
            fake_full_hashes = { [path] = "full" }
            local synchronize = make_synchronize({}, nil, {
                data = {},
                write = function() return true end,
                getDownloadDirectory = function() return "/downloads" end,
            })
            synchronize.settings.getDownloadRemoveBooks = function() return true end
            synchronize.removeBook = spy.new(function() end)
            synchronize.repository.findBookByFile = spy.new(function()
                error("Batch copies should be outside regular sync cleanup")
            end)
            synchronize.api.getBooks = function()
                return function() return nil end
            end
            assert.is_true(synchronize:markManagedDownload(path, 42, nil, nil, true))

            synchronize:pullBooks(function() end)

            assert.spy(synchronize.removeBook).was_not.called()
            assert.spy(synchronize.repository.findBookByFile).was_not.called()
        end)

        it("does not silently choose a duplicate download when the local lookup fails", function()
            local synchronize = make_link_synchronize({})
            synchronize.repository.getUnlinkedBooks = function() return false, {} end

            assert.has_error(function()
                synchronize:getBookDownloadPath({ id = 10, primary_file = { filename = "remote.epub" } })
            end, "Could not read unlinked local books")
        end)
    end)

    describe("quick sync", function()
        it("only uploads sessions and requests missing books", function()
            local synchronize = make_synchronize({})
            local calls = {}
            synchronize.checkForHealthyServer = function() return true end
            synchronize.pushAllPendingBookMetadata = function(_, _, sessions_only)
                assert.is_true(sessions_only)
                table.insert(calls, "sessions")
            end
            synchronize.pullBooks = function(_, _, new_books_only)
                assert.is_true(new_books_only)
                table.insert(calls, "downloads")
            end
            local unexpected = function() error("Unexpected full-sync operation") end
            synchronize.upload = { uploadBooks = unexpected }
            synchronize.synchronizeShelves = unexpected
            synchronize.pullBatchBookProperties = unexpected
            synchronize.removeEmptyShelves = unexpected

            synchronize:synchronizeQuick(function() end)

            assert.same({ "sessions", "downloads" }, calls)
        end)

        it("does not start work when the server is unhealthy", function()
            local synchronize = make_synchronize({})
            synchronize.checkForHealthyServer = function() return false end
            synchronize.pushAllPendingBookMetadata = function() error("Unexpected upload") end

            assert.has_error(function() synchronize:synchronizeQuick(function() end) end,
                "Cannot connect to valid server")
        end)

        it("selects session-only pending work and skips progress, annotations and matching", function()
            local synchronize = make_synchronize({})
            synchronize.repository.getBooksPendingSync = function(_, sessions, progress)
                assert.is_true(sessions)
                assert.is_false(progress)
                return { 1, 2 }
            end
            synchronize.pushBookSessions = spy.new(function() end)
            local unexpected = function() error("Unexpected full-sync operation") end
            synchronize.associateUnlinkedBooks = spy.new(unexpected)
            synchronize.pushBookMetadata = spy.new(unexpected)
            synchronize.synchronizeBookAnnotationsById = spy.new(unexpected)

            synchronize:pushAllPendingBookMetadata(function() end, true)

            assert.spy(synchronize.pushBookSessions).was.called(2)
            assert.spy(synchronize.associateUnlinkedBooks).was_not.called()
            assert.spy(synchronize.pushBookMetadata).was_not.called()
            assert.spy(synchronize.synchronizeBookAnnotationsById).was_not.called()
        end)

        it("leaves existing books untouched", function()
            fake_files = { ["/downloads/book.epub"] = "partial" }
            local synchronize = make_synchronize({})
            synchronize.getBookDownloadPath = function() return "/downloads/book.epub", true end
            synchronize.repository.upsertBook = spy.new(function() error("Unexpected book update") end)
            synchronize.pullBookProperties = spy.new(function() error("Unexpected metadata fetch") end)
            synchronize.pullBookProgress = spy.new(function() error("Unexpected progress fetch") end)

            local path, downloaded, _, metadata = synchronize:pullBook({ id = 42 }, nil, nil, function() end, true)

            assert.are.equal("/downloads/book.epub", path)
            assert.is_false(downloaded)
            assert.is_false(metadata)
            assert.spy(synchronize.repository.upsertBook).was_not.called()
            assert.spy(synchronize.pullBookProperties).was_not.called()
            assert.spy(synchronize.pullBookProgress).was_not.called()
        end)

        it("downloads and tracks new books without fetching metadata or progress", function()
            fake_files = {}
            fake_full_hashes = {}
            local path = "/downloads/new.epub"
            local synchronize = make_synchronize({})
            synchronize.getBookDownloadPath = function() return path, false end
            synchronize.downloadBook = function(_, book_id, destination)
                assert.are.equal(42, book_id)
                fake_files[destination] = "downloaded-content"
                return true
            end
            synchronize.repository.upsertBook = function() return true, 1, nil end
            synchronize.repository.linkBook = function() return true end
            synchronize.pullBookProperties = spy.new(function() end)
            synchronize.pullBookProgress = spy.new(function() end)
            synchronize.associateWithShelves = spy.new(function() end)

            local downloaded_path, downloaded = synchronize:pullBook({ id = 42 }, nil, nil, function() end, true)

            assert.are.equal(path, downloaded_path)
            assert.is_true(downloaded)
            assert.is_true(synchronize:isManagedDownload(path))
            assert.spy(synchronize.pullBookProperties).was_not.called()
            assert.spy(synchronize.pullBookProgress).was_not.called()
            assert.spy(synchronize.associateWithShelves).was_not.called()
        end)

        it("uses the lightweight catalog and never performs download cleanup", function()
            local synchronize = make_synchronize({}, nil, {
                getDownloadDirectory = function() return "/downloads" end,
            })
            synchronize.api.getBooks = function(_, with_properties)
                assert.is_false(with_properties)
                local book = { id = 42 }
                return function()
                    local current = book
                    book = nil
                    return current, 1, 1
                end
            end
            synchronize.isTargetBook = function() return true end
            synchronize.pullBook = function(_, _, _, _, _, new_books_only)
                assert.is_true(new_books_only)
                return "/downloads/book.epub", false, false, false
            end
            local util_module = require("util")
            local original_find_files = util_module.findFiles
            local cleanup = spy.new(function() end)
            util_module.findFiles = cleanup

            local ok, message = pcall(synchronize.pullBooks, synchronize, function() end, true)
            util_module.findFiles = original_find_files

            assert.is_true(ok, message)
            assert.spy(cleanup).was_not.called()
        end)

        it("reuses bulk properties instead of fetching individual book details", function()
            local properties = { title = "Bulk title", description = "Description" }
            local synchronize = make_synchronize({}, nil, {
                getDownloadDirectory = function() return "/downloads" end,
            })
            synchronize.api.getBooks = function(_, with_properties)
                assert.is_true(with_properties)
                local book = { id = 42, properties = properties }
                return function()
                    local current = book
                    book = nil
                    return current, 1, 1
                end
            end
            synchronize.isTargetBook = function() return true end
            synchronize.pullBook = function(_, book, _, _, callback)
                synchronize:pullBookProperties("/downloads/book.epub", nil, book.id, callback)
                return "/downloads/book.epub", false, false, true
            end
            local events = {}

            synchronize:pullBooks(function(event) table.insert(events, event) end)

            assert.same(properties, events[1].properties)
            assert.spy(synchronize.api.getBookProperties).was_not.called()
        end)
    end)

    describe("batch shelf downloads", function()
        it("updates verified batch copies on full sync outside the regular target shelves", function()
            local first = "/downloads/First/book.pdf"
            local second = "/downloads/Second/book.pdf"
            local changed = "/downloads/Changed/book.pdf"
            local missing = "/downloads/Missing/book.pdf"
            local session_only = "/downloads/Session-only/book.pdf"
            fake_files = {
                [first] = "partial",
                [second] = "partial",
                [changed] = "partial",
                [missing] = "partial",
                [session_only] = "partial",
            }
            fake_full_hashes = {}
            local book = { id = 42, primary_file = { filename = "book.pdf" }, shelves = { 7, 8 } }
            local properties = { title = "Catalog title", authors = "Catalog author" }
            local synchronize = make_synchronize({}, {
                getBookProperties = spy.new(function() return true, properties end),
                getBooks = function()
                    local pending = book
                    return function()
                        local current = pending
                        pending = nil
                        return current
                    end
                end,
            }, {
                getDownloadDirectory = function() return "/downloads" end,
                getDownloadTargetShelves = function() return { { id = 9 } } end,
                getDownloadRemoveBooks = function() return true end,
            })
            for path in pairs(fake_files) do
                assert.is_true(synchronize:markManagedDownload(path, 42, nil, nil, true))
            end
            fake_full_hashes[changed] = "changed-bytes"
            fake_files[missing] = nil
            assert.is_true(synchronize:markSessionOnlyBook(1, session_only, "partial"))
            synchronize.checkForHealthyServer = function() return true end
            synchronize.pushAllPendingBookMetadata = function() end
            synchronize.synchronizeShelves = function() end
            synchronize.removeEmptyShelves = function() end
            synchronize.pullBook = spy.new(function() error("Unexpected regular download") end)
            synchronize.removeBook = spy.new(function() error("Unexpected batch cleanup") end)
            local updated = {}

            synchronize:synchronizeAll(function(event)
                if event.state == "metadata-properties" then
                    updated[event.book_path] = event.properties
                end
            end)

            assert.same({ [first] = properties, [second] = properties }, updated)
            assert.spy(synchronize.api.getBookProperties).was.called(1)
            assert.spy(synchronize.pullBook).was_not.called()
            assert.spy(synchronize.removeBook).was_not.called()
        end)

        it("registers new PDFs as managed downloads and syncs metadata to the final shelf path", function()
            fake_files = {}
            fake_full_hashes = {}
            stub(os, "rename").invokes(function(source, destination)
                if fake_files[source] == nil then
                    return nil, "missing source"
                end
                fake_files[destination] = fake_files[source]
                fake_files[source] = nil
                return true
            end)
            local properties = { title = "Catalog title", authors = "Catalog author" }
            local synchronize = make_synchronize({}, {
                getBookProperties = spy.new(function() return true, properties end),
                getBooks = function()
                    local pending = { id = 42, primary_file = { filename = "book.pdf" }, shelves = { 7 } }
                    return function()
                        local current = pending
                        pending = nil
                        return current
                    end
                end,
            }, {
                data = {},
                write = function() return true end,
                getDownloadDirectory = function() return "/downloads" end,
            })
            synchronize.repository.findBooksByGrimmoryId = function() return true, {} end
            synchronize.repository.upsertBook = function()
                return true, 1, nil
            end
            synchronize.repository.linkBook = function() return true end
            synchronize.downloadBook = function(_, _, path)
                fake_files[path] = "downloaded-book"
                return true, path
            end
            synchronize.associateWithShelves = function() end
            synchronize.pullBookProgress = function() end
            synchronize.doc_metadata = {
                setBookProperties = spy.new(function(_, path)
                    assert.are.equal("downloaded-book", fake_files[path])
                    return true, true
                end),
            }
            local metadata_messages = {}

            local summary = synchronize:downloadShelves({ { id = 7, name = "Selected" } }, function(message)
                if message.state == "metadata-properties" then
                    assert.are.equal("downloaded-book", fake_files[message.book_path])
                    table.insert(metadata_messages, message)
                end
            end)

            local path = "/downloads/Selected (7)/book.pdf"
            assert.are.equal(1, summary.downloaded)
            assert.are.equal(1, #metadata_messages)
            assert.is_false(synchronize:isSessionOnlyLink(nil, path))
            assert.spy(synchronize.api.getBookProperties).was.called_with(synchronize.api, 42)
            assert.are.equal("metadata-properties", metadata_messages[1].state)
            assert.are.equal(path, metadata_messages[1].book_path)
            assert.same(properties, metadata_messages[1].properties)
            assert.spy(synchronize.doc_metadata.setBookProperties).was_not.called()
            assert.is_true(synchronize:isManagedDownload(path))
            assert.is_true(synchronize:isBatchManagedDownload(path))
            assert.is_nil(fake_files[path .. ".grimmory-batch.tmp"])
        end)

        it("promotes a verified PDF reused for a selected shelf and updates its metadata without a download", function()
            local path = "/downloads/Selected/book.pdf"
            fake_files = { [path] = "partial" }
            fake_full_hashes = { [path] = "full" }
            local properties = { title = "Updated catalog title" }
            local synchronize = make_synchronize({}, {
                getBookProperties = function() return true, properties end,
            }, {
                data = {
                    managed_downloads = {
                        [path] = {
                            book_md5 = "partial",
                            full_md5 = "full",
                            grimmory_id = 42,
                            batch_download = false,
                        },
                    },
                },
                getDownloadDirectory = function() return "/downloads" end,
            })
            synchronize.repository.findBooksByGrimmoryId = function()
                return true, { { id = 1, book_path = path, book_md5 = "partial" } }
            end
            synchronize.repository.upsertBook = function()
                return true, 1, 42
            end
            synchronize.downloadBook = spy.new(function() error("Unexpected download") end)
            synchronize.associateWithShelves = function() end
            synchronize.pullBookProgress = function() end
            synchronize.doc_metadata = {
                setBookProperties = spy.new(function() return true, true end),
            }
            local metadata_messages = {}

            local _, downloaded, _, metadata_updated = synchronize:pullBook({
                id = 42,
                primary_file = { filename = "book.pdf" },
            }, nil, "/downloads/Selected", function(message)
                table.insert(metadata_messages, message)
            end)

            assert.is_false(downloaded)
            assert.is_true(metadata_updated)
            assert.is_true(synchronize:isBatchManagedDownload(path))
            assert.spy(synchronize.downloadBook).was_not.called()
            assert.are.equal("metadata-properties", metadata_messages[1].state)
            assert.are.equal(path, metadata_messages[1].book_path)
            assert.same(properties, metadata_messages[1].properties)
            assert.spy(synchronize.doc_metadata.setBookProperties).was_not.called()
        end)

        it("cleans up failed batch staging files without exposing a partial book", function()
            fake_files = {}
            fake_full_hashes = {}
            local synchronize = make_synchronize({}, nil, {
                getDownloadDirectory = function() return "/downloads" end,
            })
            synchronize.repository.findBooksByGrimmoryId = function() return true, {} end
            synchronize.downloadBook = function(_, _, destination)
                fake_files[destination] = "partial"
                return false, "network failed"
            end

            local ok = pcall(function()
                synchronize:pullBook({
                    id = 42,
                    primary_file = { filename = "book.epub" },
                }, nil, "/downloads/Selected")
            end)

            assert.is_false(ok)
            assert.is_nil(fake_files["/downloads/Selected/book.epub"])
            assert.is_nil(fake_files["/downloads/Selected/book.epub.grimmory-batch.tmp"])
        end)

        it("copies shared books to each safe shelf folder and continues after book errors", function()
            local books = {
                { id = 10, primary_file = { filename = "shared.epub" }, shelves = { 1, 2 } },
                { id = 20, primary_file = { filename = "failed.epub" }, shelves = { 1 } },
                { id = 30, primary_file = { filename = "other.epub" }, shelves = { 3 } },
            }
            local synchronize = make_synchronize({}, {
                getBooks = function()
                    local index = 0
                    return function()
                        index = index + 1
                        return books[index]
                    end
                end,
            }, {
                getDownloadDirectory = function() return "/downloads" end,
            })
            local destinations = {}
            synchronize.pullBook = function(_, book, _, directory)
                local path = directory .. "/" .. book.primary_file.filename
                table.insert(destinations, path)
                if book.id == 20 then
                    error("download failed")
                end
                return path, true
            end
            local events = {}

            local summary = synchronize:downloadShelves({
                { id = 1, name = "Fiction/" },
                { id = 2, name = "Fiction\\" },
            }, function(event)
                table.insert(events, event)
            end)

            assert.are.same({
                "/downloads/Fiction_ (1)/shared.epub",
                "/downloads/Fiction_ (1)/failed.epub",
                "/downloads/Fiction_ (2)/shared.epub",
            }, destinations)
            assert.are.equal(3, summary.total)
            assert.are.equal(2, summary.downloaded)
            assert.are.equal(1, summary.failed)
            assert.are.equal("batch-book-error", events[3].state)
            assert.are.equal(3, events[4].completed)
        end)
    end)
end)
