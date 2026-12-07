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
                close = function() end,
            }
            fake_database = {
                set_busy_timeout = function() end,
                prepare = function() return statement end,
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

        it("looks up books using the resolved path", function()
            local ok, book_id = GrimmoryLocalRepository:findBookByFile("book.epub", "md5")

            assert.is_true(ok)
            assert.are.equal(7, book_id)
            assert.spy(statement.bind).was.called_with(statement, "/books/book.epub", "md5")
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
