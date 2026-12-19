local assert = require 'luassert'
local match = require 'luassert.match'
local spy = require 'luassert.spy'
local stub = require 'luassert.stub'

package.path = "grimmory.koplugin/?.lua;" .. package.path

local fake_logger = {
    err = spy.new(function() end),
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

local fake_cache = {}

package.preload["cache"] = function()
    return {
        new = function()
            return {
                get = function(key)
                    return fake_cache[key]
                end,
                insert = function(key, value)
                    fake_cache[key] = value
                end
            }
        end,
    }
end

local fake_doc_settings = {}
local DocSettings = {
    open = function()
        return fake_doc_settings
    end,
}

package.preload["docsettings"] = function()
    return DocSettings
end

package.preload["document/documentregistry"] = function()
    return {
        hasProvider = spy.new(function() return false end),
    }
end

package.preload["util"] = function()
    return {
        partialMD5 = function() return "example" end
    }
end

local GrimmoryDocMetadata = require("grimmory/doc_metadata")

describe("GrimmoryDocMetadata", function()
    before_each(function()
        fake_doc_settings["readSetting"] = stub:new({}, "readSetting")
        for key in pairs(fake_cache) do
            fake_cache[key] = nil
        end
    end)

    describe("setBookProperties", function()
        it("preserves a metadata reset after the custom sidecar is deleted", function()
            local path = "/books/reset.pdf"
            local data = {
                grimmory_imported_props = nil,
            }
            local sidecar = {
                readSetting = function(_, key, default)
                    if data[key] == nil then data[key] = default end
                    return data[key]
                end,
                saveSetting = function(_, key, value) data[key] = value end,
                flushCustomMetadata = function() return true end,
            }
            DocSettings.findCustomMetadataFile = function() return nil end
            DocSettings.openSettingsFile = function() return sidecar end
            DocSettings.flushCustomMetadata = sidecar.flushCustomMetadata
            local settings = {
                data = { grimmory_imported_props = { [path] = { title = "Catalog title" } } },
                write = function() return true end,
            }
            local metadata = GrimmoryDocMetadata:new({ settings = settings })

            local ok, changed = metadata:setBookProperties(path, { title = "New catalog title" })

            assert.is_true(ok)
            assert.is_false(changed)
            assert.same({}, data.custom_props)
        end)

        it("refreshes imported PDF metadata without overwriting a local edit or original props", function()
            local path = "/books/book.pdf"
            local original = { title = "Embedded title", pages = 20 }
            local data = {}
            local sidecar = {
                readSetting = function(_, key, default)
                    if data[key] == nil then data[key] = default end
                    return data[key]
                end,
                saveSetting = function(_, key, value) data[key] = value end,
                flushCustomMetadata = spy.new(function(_, file)
                    assert.are.equal(path, file)
                    return true
                end),
            }
            DocSettings.findCustomMetadataFile = function() return nil end
            DocSettings.openSettingsFile = function() return sidecar end
            DocSettings.flushCustomMetadata = sidecar.flushCustomMetadata
            fake_doc_settings.readSetting.on_call_with(match._, "doc_props").returns(original)
            fake_doc_settings.readSetting.on_call_with(match._, "doc_pages").returns(nil)
            local metadata = GrimmoryDocMetadata:new()

            local ok, changed = metadata:setBookProperties(path, { title = "Catalog title", authors = "Author" })
            assert.is_true(ok)
            assert.is_true(changed)
            assert.same({ title = "Catalog title", authors = "Author" }, data.custom_props)
            assert.same(original, data.doc_props)
            assert.are_not.equal(original, data.doc_props)

            data.custom_props.title = "My title"
            ok, changed = metadata:setBookProperties(path, { title = "New catalog title", authors = "New author" })
            assert.is_true(ok)
            assert.is_true(changed)
            assert.same({ title = "My title", authors = "New author" }, data.custom_props)

            ok, changed = metadata:setBookProperties(path, { title = "New catalog title" })
            assert.is_true(ok)
            assert.is_false(changed)
            assert.are.equal("New author", data.custom_props.authors)
            assert.spy(sidecar.flushCustomMetadata).was.called(2)
        end)
    end)

    describe("getIdentifier", function()
        it("reads value", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = "foo:bar"
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getIdentifier("example", "foo")
            assert.are.equal("bar", actual)
        end)

        it("allows special characters in key", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = "^foo*:b ar:baz"
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getIdentifier("example", "^foo*:b ar")
            assert.are.equal("baz", actual)
        end)

        it("uses last value when duplicates", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = "foo:bar\nfoo:baz"
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getIdentifier("example", "foo")
            assert.are.equal("baz", actual)
        end)

        it("handles missing identifiers doc prop", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({})

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getISBN("example")
            assert.are.equal(nil, actual)
        end)
    end)

    describe("getISBN", function()
        it("is nil when no ISBN", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = ""
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getISBN("example")
            assert.are.equal(nil, actual)
        end)

        it("reads urn:isbn identifier", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = "urn:isbn:1234"
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getISBN("example")
            assert.are.equal("1234", actual)
        end)

        it("prioritizes isbn13 identifier", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = "isbn:4567\nisbn13:1234"
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getISBN("example")
            assert.are.equal("1234", actual)
        end)
    end)

    describe("getASIN", function()
        it("reads urn:amazon", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = "urn:amazon:ABC123"
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getASIN("example")
            assert.are.equal("ABC123", actual)
        end)

        it("prioritizes amazon over urn:amazon", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = "mobi-asin:DEF456\namazon:ABC123"
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getASIN("example")
            assert.are.equal("ABC123", actual)
        end)

        it("reads amazon asin", function()
            fake_doc_settings.readSetting
                .on_call_with(match._, "doc_props")
                .returns({
                    identifiers = "amazon:ABC123"
                })

            local metadata = GrimmoryDocMetadata:new()

            local actual = metadata:getASIN("example")
            assert.are.equal("ABC123", actual)
        end)
    end)
end)