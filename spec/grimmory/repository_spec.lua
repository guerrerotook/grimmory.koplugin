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

local fake_database
local open_database = spy.new(function()
    if not fake_database then
        error("database access is not expected")
    end
    return fake_database
end)

package.preload["lua-ljsqlite3/init"] = function()
    return {
        open = open_database,
    }
end

package.preload["datastorage"] = function()
    return {
        getSettingsDir = function() return "/tmp" end
    }
end

local fake_util = {
    directoryExists = function() return false end,
    findFiles = function() end,
    partialMD5 = spy.new(function() return "md5" end),
}

package.preload["util"] = function()
    return fake_util
end

local resolved_path
package.preload["ffi/util"] = function()
    return {
        realpath = function() return resolved_path end,
    }
end

package.preload["grimmory/plugin_metadata"] = function()
    return {
        getPluginPath = function() return "/tmp" end
    }
end

local GrimmoryLocalRepository = require("grimmory/repository")

describe("GrimmoryLocalRepository", function()
    describe("book persistence", function()
        local statement

        before_each(function()
            resolved_path = "/books/book.epub"
            statement = {
                bind = spy.new(function() end),
                step = function() return { "7", "42" } end,
                rows = function()
                    return coroutine.wrap(function()
                    end)
                end,
                close = function() end,
            }
            fake_database = {
                set_busy_timeout = function() end,
                prepare = function() return statement end,
                exec = function() end,
                close = function() end,
            }
            open_database:clear()
            fake_util.partialMD5:clear()
            fake_logger.err:clear()
        end)

        after_each(function()
            fake_database = nil
        end)

        it("stores and hashes the resolved path when inserting a book", function()
            local ok, book_id, grimmory_id = GrimmoryLocalRepository:upsertBook("/books/../books/book.epub")

            assert.is_true(ok)
            assert.are.equal(7, book_id)
            assert.are.equal(42, grimmory_id)
            assert.spy(fake_util.partialMD5).was.called_with("/books/book.epub")
            assert.spy(statement.bind).was.called_with(statement, "/books/book.epub", "md5")
            assert.spy(statement.bind).was.called(2)
        end)

        it("updates a canonical row with an explicitly supplied Grimmory ID", function()
            statement = {
                bind = spy.new(function() end),
                step = function() return { "7", "42" } end,
                rows = function()
                    return coroutine.wrap(function()
                    end)
                end,
                close = function() end,
            }

            local ok, book_id, grimmory_id =
                GrimmoryLocalRepository:upsertBook("/books/book.epub", 43)

            assert.is_true(ok)
            assert.are.equal(7, book_id)
            assert.are.equal(43, grimmory_id)
            assert.spy(statement.bind).was.called_with(statement, 43, 7)
        end)

        it("looks up books using the resolved path", function()
            local ok, book_id = GrimmoryLocalRepository:findBookByFile("book.epub", "md5")

            assert.is_true(ok)
            assert.are.equal(7, book_id)
            assert.spy(statement.bind).was.called_with(statement, "/books/book.epub", "md5")
        end)

        it("reconciles a legacy stored alias to the canonical path", function()
            local update_binding
            fake_database.exec = function() end
            fake_database.prepare = function(_, sql)
                if sql:match("SELECT id, grimmory_id") then
                    return {
                        bind = function() end,
                        step = function() return nil end,
                        close = function() end,
                    }
                end
                if sql:match("SELECT id, book_path, grimmory_id") then
                    return {
                        bind = function() end,
                        rows = function()
                            return coroutine.wrap(function()
                                coroutine.yield({ "7", "/books/legacy/book.epub", "42" })
                            end)
                        end,
                        close = function() end,
                    }
                end
                if sql:match("UPDATE book") then
                    return {
                        bind = function(_, canonical_path, book_id)
                            update_binding = { canonical_path, book_id }
                        end,
                        step = function() end,
                        close = function() end,
                    }
                end
                return statement
            end

            local ok, book_id, grimmory_id =
                GrimmoryLocalRepository:findBookByFile("/books/book.epub", "md5")

            assert.is_true(ok)
            assert.are.equal(7, book_id)
            assert.are.equal(42, grimmory_id)
            assert.are.same({ "/books/book.epub", 7 }, update_binding)
        end)

        describe("colliding canonical paths", function()
            local books, sessions, statuses, operations

            local function setupDatabase(canonical_id, alias_id)
                books = {
                    { id = 7, path = "/books/book.epub", hash = "md5", remote = canonical_id },
                    { id = 8, path = "/books/alias.epub", hash = "md5", remote = alias_id },
                }
                sessions = {
                    { id = 1, book_id = 7, event_time = 150 },
                    { id = 2, book_id = 8, event_time = 250 },
                }
                statuses = {
                    { book_id = 7, sync_type = "sessions", timestamp = 200 },
                    { book_id = 8, sync_type = "sessions", timestamp = 100 },
                    { book_id = 8, sync_type = "progress", timestamp = 80 },
                }
                operations = {}
                fake_database.exec = function(_, sql)
                    table.insert(operations, sql)
                end
                fake_database.prepare = function(_, sql)
                    local args = {}
                    local stmt = {
                        bind = function(_, ...)
                            args = { ... }
                        end,
                        close = function() end,
                    }
                    if sql:match("SELECT id, grimmory_id") then
                        stmt.step = function()
                            for _, book in ipairs(books) do
                                if book.path == args[1] and book.hash == args[2] then
                                    return { book.id, book.remote }
                                end
                            end
                        end
                    elseif sql:match("SELECT id, book_path, grimmory_id") then
                        stmt.rows = function()
                            return coroutine.wrap(function()
                                for _, book in ipairs(books) do
                                    if book.hash == args[1] then
                                        coroutine.yield({ book.id, book.path, book.remote })
                                    end
                                end
                            end)
                        end
                    elseif sql:match("SET grimmory_id") then
                        stmt.step = function()
                            for _, book in ipairs(books) do
                                if book.id == args[2] then
                                    book.remote = args[1]
                                end
                            end
                        end
                    else
                        error("Unexpected SQL: " .. sql)
                    end
                    return stmt
                end
            end

            it("keeps each row's sessions and sync timestamps unchanged", function()
                setupDatabase(42, 42)
                local original_books = {
                    { id = 7, path = "/books/book.epub", hash = "md5", remote = 42 },
                    { id = 8, path = "/books/alias.epub", hash = "md5", remote = 42 },
                }
                local original_sessions = {
                    { id = 1, book_id = 7, event_time = 150 },
                    { id = 2, book_id = 8, event_time = 250 },
                }
                local original_statuses = {
                    { book_id = 7, sync_type = "sessions", timestamp = 200 },
                    { book_id = 8, sync_type = "sessions", timestamp = 100 },
                    { book_id = 8, sync_type = "progress", timestamp = 80 },
                }

                local ok, book_id, grimmory_id =
                    GrimmoryLocalRepository:findBookByFile("/books/book.epub", "md5")

                assert.is_true(ok)
                assert.are.equal(7, book_id)
                assert.are.equal(42, grimmory_id)
                assert.are.same(original_books, books)
                assert.are.same(original_sessions, sessions)
                assert.are.same(original_statuses, statuses)
                assert.are.same({ "BEGIN", "COMMIT" }, operations)
            end)

            it("persists an alias's link on an unlinked canonical row", function()
                setupDatabase(nil, 42)

                local ok, book_id, grimmory_id =
                    GrimmoryLocalRepository:findBookByFile("/books/book.epub", "md5")

                assert.is_true(ok)
                assert.are.equal(7, book_id)
                assert.are.equal(42, grimmory_id)
                assert.are.equal(42, books[1].remote)
                assert.are.equal(42, books[2].remote)
                assert.are.equal(8, sessions[2].book_id)
                assert.are.equal(100, statuses[2].timestamp)
            end)

            it("rejects conflicting existing aliases without changing either row", function()
                setupDatabase(42, 43)

                local ok, book_id, grimmory_id =
                    GrimmoryLocalRepository:findBookByFile("/books/book.epub", "md5")

                assert.is_false(ok)
                assert.is_nil(book_id)
                assert.is_nil(grimmory_id)
                assert.are.equal(42, books[1].remote)
                assert.are.equal(43, books[2].remote)
                assert.are.equal(7, sessions[1].book_id)
                assert.are.equal(8, sessions[2].book_id)
                assert.are.equal(200, statuses[1].timestamp)
                assert.are.equal(100, statuses[2].timestamp)
                assert.are.same({ "BEGIN", "ROLLBACK" }, operations)
            end)

            it("rejects reassociation when another alias retains the old identity", function()
                setupDatabase(42, 42)

                local ok, book_id, grimmory_id =
                    GrimmoryLocalRepository:upsertBook("/books/book.epub", 43)

                assert.is_false(ok)
                assert.is_nil(book_id)
                assert.is_nil(grimmory_id)
                assert.are.equal(42, books[1].remote)
                assert.are.equal(42, books[2].remote)
                assert.are.same({ "BEGIN", "ROLLBACK" }, operations)

                local found, found_id, found_remote =
                    GrimmoryLocalRepository:findBookByFile("/books/alias.epub", "md5")
                assert.is_true(found)
                assert.are.equal(7, found_id)
                assert.are.equal(42, found_remote)
            end)

            it("rejects reassociation when only the alias has a conflicting identity", function()
                setupDatabase(nil, 42)

                local ok = GrimmoryLocalRepository:upsertBook("/books/book.epub", 43)

                assert.is_false(ok)
                assert.is_nil(books[1].remote)
                assert.are.equal(42, books[2].remote)
                assert.are.same({ "BEGIN", "ROLLBACK" }, operations)
            end)

            it("allows reassociation when no other alias has an identity", function()
                setupDatabase(42, nil)

                local ok, book_id, grimmory_id =
                    GrimmoryLocalRepository:upsertBook("/books/book.epub", 43)

                assert.is_true(ok)
                assert.are.equal(7, book_id)
                assert.are.equal(43, grimmory_id)
                assert.are.equal(43, books[1].remote)
                assert.is_nil(books[2].remote)
            end)
        end)

        it("reports unresolved paths without hashing or accessing the database", function()
            resolved_path = nil

            assert.is_false(GrimmoryLocalRepository:upsertBook("/missing.epub"))
            assert.is_false(GrimmoryLocalRepository:findBookByFile("/missing.epub", "md5"))

            assert.spy(fake_util.partialMD5).was_not.called()
            assert.spy(open_database).was_not.called()
            assert.spy(fake_logger.err).was.called(2)
        end)

        it("links an existing book by ID without changing its path or reading history", function()
            local ok = GrimmoryLocalRepository:linkBook(7, 42)

            assert.is_true(ok)
            assert.spy(statement.bind).was.called_with(statement, 42, 7)
            assert.spy(fake_util.partialMD5).was_not.called()
        end)

    end)

    it("reports database failures when looking up or linking unlinked books", function()
        fake_database = nil
        fake_logger.err:clear()

        local ok, books = GrimmoryLocalRepository:getUnlinkedBooks(true)

        assert.is_false(ok)
        assert.are.same({}, books)
        assert.is_false(GrimmoryLocalRepository:linkBook(7, 42))
        assert.spy(fake_logger.err).was.called(2)
    end)

    describe("getSessionCutoff", function()
        it("excludes events that may still belong to an in-flight session", function()
            local now = 1786960000

            local cutoff = GrimmoryLocalRepository.getSessionCutoff(now)

            assert.is_true(cutoff < now)
            assert.are.equal(180, now - cutoff)
        end)

        it("defaults to the current time", function()
            local cutoff = GrimmoryLocalRepository.getSessionCutoff()

            assert.is_true(cutoff <= os.time())
            assert.is_true(cutoff >= os.time() - 181)
        end)
    end)
end)
