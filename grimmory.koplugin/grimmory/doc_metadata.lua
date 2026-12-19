local Cache = require("cache")
local DocSettings = require("docsettings")
local DocumentRegistry = require("document/documentregistry")
local util = require("util")

local GrimmoryLogger = require("grimmory/logger")
local logger = GrimmoryLogger:new()

local function apply_dom_version(settings)
    -- Hack to prevent us from getting a weird message from koreader
    -- There may be another way but this seems to be the simplest
    -- and we only set it if it's not already set.
    settings:saveSetting(
        "cre_dom_version",
        settings:readSetting("cre_dom_version", 20200223)
    )
end

---@class GrimmoryDocMetadata
---@field private props_cache any
---@field private ui any
local DocMetadata = {}

function DocMetadata:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    o:init()
    return o
end

function DocMetadata:init()
    self.props_cache = Cache:new({ slots = 1024 })
end

function DocMetadata:purge(path)
    local settings = self:getDocSettings(path)

    if settings ~= nil then
        settings:purge()
    end
end

function DocMetadata:getDocSettings(path, fresh)
    if self.ui and self.ui.document ~= nil and self.ui.document.file ~= nil then
        if self.ui.document.file == path and self.ui.doc_settings then
            if fresh then
                local settings = DocSettings:open(path)

                self.ui.doc_settings.data = settings.data
            end

            return self.ui.doc_settings
        end
    end

    return DocSettings:open(path)
end

function DocMetadata:getDocProps(path)
    local book_md5 = util.partialMD5(path)

    local cache_value = self.props_cache:get(book_md5)
    if cache_value ~= nil then
        logger:dbg("Props Cache Hit", path)
        return cache_value
    end

    local settings = self:getDocSettings(path)

    local props = settings:readSetting("doc_props")

    if props ~= nil then
        self.props_cache:insert(book_md5, props)
        return props
    end

    logger:dbg("Falling back to reading document directly")

    -- If still no book_props, open the document to get them
    local document = DocumentRegistry:hasProvider(path) and DocumentRegistry:openDocument(path)
    if document then
        local loaded = true
        if document.loadDocument then -- CreDocument
            -- load only metadata
            if not document:loadDocument(false) then
                -- failed loading, calling other methods would segfault
                loaded = false
            end
        end

        if loaded then
            props = document:getProps()
            if props and not document.loadDocument then
                props.pages = document:getPageCount()
            end
        end
        document:close()
    end

    if props ~= nil then
        self.props_cache:insert(book_md5, props)
        return props
    end

    logger:dbg("No props can be found")

    self.props_cache:insert(book_md5, {})
    return {}
end

--- Writes KOReader's custom metadata sidecar without touching reading data or book bytes.
function DocMetadata:setBookProperties(path, properties)
    if not DocSettings.findCustomMetadataFile or not DocSettings.flushCustomMetadata then
        if not self.warned_about_custom_metadata then
            logger:warn("This KOReader version does not support custom book metadata")
            self.warned_about_custom_metadata = true
        end
        return true, false
    end

    local custom_file = DocSettings:findCustomMetadataFile(path)
    local settings = DocSettings.openSettingsFile(custom_file)
    local custom = settings:readSetting("custom_props", {})
    local imported = settings:readSetting("grimmory_imported_props", {})
    local persistent = {}
    local persistent_by_path = nil
    if self.settings and self.settings.data then
        persistent_by_path = self.settings.data.grimmory_imported_props or {}
        self.settings.data.grimmory_imported_props = persistent_by_path
        persistent = persistent_by_path[path] or {}
        persistent_by_path[path] = persistent
    end
    local changed = false

    for key, value in pairs(properties) do
        -- Only update fields that are empty or still have the last imported value.
        local last_imported = persistent[key]
        if last_imported == nil then
            last_imported = imported[key]
        end
        if custom[key] == nil and persistent[key] ~= nil then
            -- The field was explicitly reset in KOReader. Keep the reset and
            -- do not restore the catalog value on a later sync.
        elseif custom[key] ~= value and (custom[key] == nil or custom[key] == last_imported) then
            custom[key] = value
            imported[key] = value
            persistent[key] = value
            changed = true
        end
    end

    if not changed then
        return true, false
    end

    settings:saveSetting("grimmory_imported_props", imported)
    settings:saveSetting("custom_props", custom)

    if self.settings and type(self.settings.write) == "function" then
        pcall(self.settings.write, self.settings)
    end

    if not settings:readSetting("doc_props") then
        local original = {}
        for key, value in pairs(self:getDocProps(path)) do
            if key ~= "display_title" then
                original[key] = value
            end
        end
        original.pages = self:getDocSettings(path):readSetting("doc_pages") or original.pages
        settings:saveSetting("doc_props", original)
    end

    if not settings:flushCustomMetadata(path) then
        return false, "Could not save KOReader book metadata: " .. path
    end
    return true, true
end

function DocMetadata:getIdentifiers(path)
    local props = self:getDocProps(path)
    if type(props.identifiers) ~= "string" or props.identifiers == "" then
        return {}
    end

    local identifiers = {}

    for key, value in props.identifiers:gmatch("([^\n]+):([^\n:]+)") do
        identifiers[key:lower()] = value
    end

    return identifiers
end

function DocMetadata:getIdentifier(path, typeOrTypes)
    local identifiers = self:getIdentifiers(path)

    if type(typeOrTypes) ~= "table" then
        typeOrTypes = { typeOrTypes }
    end

    for _, key in ipairs(typeOrTypes) do
        if identifiers[key] then
            return identifiers[key]
        end
    end

    return nil
end

function DocMetadata:getISBN(path)
    return self:getIdentifier(
        path,
        {
            "isbn13",
            "urn:isbn13",
            "isbn10",
            "isbn",
            "urn:isbn",
        }
    )
end

function DocMetadata:getASIN(path)
    return self:getIdentifier(
        path,
        { "amazon", "urn:amazon", "mobi-asin" }
    )
end

function DocMetadata:getTitle(path)
    return self:getDocProps(path).title
end

function DocMetadata:getAuthor(path)
    return self:getDocProps(path).authors
end

---@param path string
---@param book Book
function DocMetadata:isBook(path, book)
    local isbn = self:getISBN(path)
    local asin = self:getASIN(path)

    if isbn and isbn == book.metadata.isbn10 then
        return true
    end

    if isbn and isbn == book.metadata.isbn13 then
        return true
    end

    if asin and asin == book.metadata.asin then
        return true
    end

    return false
end

---@param path string
function DocMetadata:clearProgress(path)
    local settings = self:getDocSettings(path)

    apply_dom_version(settings)

    settings:delSetting("percent_finished")
    settings:delSetting("last_xpointer")
    settings:delSetting("last_page")

    settings:flush()
end

---@param path string
---@param percent number | nil
---@param xpointer string | nil
---@param page number | nil
function DocMetadata:setProgress(path, percent, xpointer, page)
    local settings = self:getDocSettings(path)

    apply_dom_version(settings)

    if percent ~= nil then
        settings:saveSetting("percent_finished", percent / 100)
    end

    if xpointer ~= nil then
        settings:saveSetting("last_xpointer", xpointer)
    end

    if page ~= nil then
        settings:saveSetting("last_page", page)
    end

    settings:flush()
end

function DocMetadata:getAnnotations(path)
    local settings = self:getDocSettings(path)

    return settings:readSetting("annotations") or {}
end

function DocMetadata:setAnnotations(path, annotations)
    local settings = self:getDocSettings(path)

    settings:saveSetting("annotations_externally_modified", true)
    settings:saveSetting("annotations", annotations)

    settings:flush()
end

---@param book_path string
---@return integer[]
function DocMetadata:getModifiedGrimmoryAnnotations(path)
    local settings = self:getDocSettings(path)

    return settings:readSetting("modified_grimmory_annotations") or {}
end

---@param book_path string
---@param grimmory_id integer
function DocMetadata:removeModifiedGrimmoryAnnotation(path, grimmory_id)
    local settings = self:getDocSettings(path)
    local existing_grimmory_ids = settings:readSetting("modified_grimmory_annotations") or {}

    local new_grimmory_ids = {}
    for _, v in ipairs(existing_grimmory_ids) do
        if v ~= grimmory_id then
            table.insert(new_grimmory_ids, v)
        end
    end

    if #new_grimmory_ids == #existing_grimmory_ids then
        -- No change, skip save
        return
    end

    if #new_grimmory_ids == 0 then
        settings:delSetting("modified_grimmory_annotations")
    else
        settings:saveSetting("modified_grimmory_annotations", new_grimmory_ids)
    end

    settings:flush()
end

---@param book_path string
---@param grimmory_id integer
function DocMetadata:appendModifiedGrimmoryAnnotation(path, grimmory_id)
    local settings = self:getDocSettings(path)
    local grimmory_ids = settings:readSetting("modified_grimmory_annotations") or {}

    for _, v in ipairs(grimmory_ids) do
        if v == grimmory_id then
            -- Already exists, skip everything else.
            return
        end
    end

    table.insert(grimmory_ids, grimmory_id)

    settings:saveSetting("modified_grimmory_annotations", grimmory_ids)
    settings:flush()
end

return DocMetadata