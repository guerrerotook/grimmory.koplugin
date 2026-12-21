local _ = require("gettext")
local http = require("socket.http")
local https = require("ssl.https")
local json = require("json")
local ltn12 = require("ltn12")

local PluginMetadata = require("grimmory/plugin_metadata")
local GrimmoryDateTime = require("grimmory/datetime")
local GrimmoryLogger = require("grimmory/logger")

local logger = GrimmoryLogger:new()


---@param value any
---@param converter function
local function from_json_value(value, converter, default_value)
    if value == nil then
        return default_value
    end

    return converter(value)
end

local function from_json_string(value, default_value)
    return from_json_value(value, tostring, default_value)
end

local function from_json_number(value, default_value)
    return from_json_value(value, tonumber, default_value)
end

local function from_json_bool(value, default_value)
    if value == nil then
        return default_value == true
    end

    return value == true
end

---@param timestamp number
local function to_iso8601(timestamp)
    if timestamp == nil then
        return nil
    end

    local parsed = os.date("!*t", timestamp)
    return string.format(
        "%04d-%02d-%02dT%02d:%02d:%02dZ",
        parsed.year,
        parsed.month,
        parsed.day,
        parsed.hour,
        parsed.min,
        parsed.sec
    )
end

---@param value string
local function from_iso8601(value)
    local year, month, day, hour, min, sec = value:match(
        "(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)"
    )

    -- Grimmory sends UTC, so the fields cannot be handed to `os.time`
    -- without correcting for the device's offset.
    return GrimmoryDateTime.fromUTC({
        year = year,
        month = month,
        day = day,
        hour = hour,
        min = min,
        sec = sec
    })
end

local function from_json_iso8601(value)
    value = from_json_string(value)

    if value == nil then
        return nil
    end

    return from_iso8601(value)
end

-- Grimmory stores locations as a bounded string column.
local MAX_LOCATION_LENGTH = 500

---@param location string | nil
---@return string | nil
local function truncate_location(location)
    if location == nil then
        return nil
    end

    return location:sub(1, MAX_LOCATION_LENGTH)
end

---@param duration_seconds number
---@return string
local function to_duration_formatted(duration_seconds)
    local hours = math.floor(duration_seconds / 3600)
    local minutes = math.floor((duration_seconds % 3600) / 60)

    return string.format("%dh %dm", hours, minutes)
end

---@class BookMetadata
---@field isbn13 string | nil
---@field isbn10 string | nil
---@field asin string | nil
---@field title string | nil

---@class BookFile
---@field filename string

---@class Book
---@field id number
---@field added_on number
---@field shelves number[]
---@field metadata BookMetadata
---@field primary_file BookFile | nil

---@class GrimmoryAnnotation
---@field id number | nil
---@field book_id number
---@field created_at number
---@field updated_at number | nil
---@field cfi string
---@field text string
---@field note string | nil
---@field chapter string
---@field color string
---@field style string

local function parse_book(book)
    local shelves = {}

    local book_shelves = book["shelves"] or {}
    if book_shelves then
        for _, shelf in ipairs(book_shelves) do
            table.insert(shelves, from_json_number(shelf.id))
        end
    end

    local book_metadata = book["metadata"] or {}
    ---@type BookMetadata
    local metadata = {
        isbn10 = from_json_string(book_metadata["isbn10"]),
        isbn13 = from_json_string(book_metadata["isbn13"]),
        asin = from_json_string(book_metadata["asin"]),
        title = from_json_string(book_metadata["title"]),
    }

    local primary_file = nil

    local book_primary_file = book["primaryFile"]

    if book_primary_file ~= nil then
        primary_file = {
            filename = from_json_string(book_primary_file["fileName"])
        }
    end

    return {
        id = from_json_number(book.id),
        added_on = from_json_iso8601(book["addedOn"]),
        shelves = shelves,
        metadata = metadata,
        primary_file = primary_file
    }
end

local function getUserAgent()
    return "grimmory.koplugin/" .. PluginMetadata.getVersion() .. " (" .. PluginMetadata.getRepository() .. ")"
end

---@param value string
---@return string
local function url_escape(value)
    return tostring(value):gsub("[^%w%-%.%_%~]", function(character)
        return string.format("%%%02X", string.byte(character))
    end)
end

-- A multipart part name or filename cannot carry a quote or a newline
-- without breaking the headers that describe it.
---@param value string
---@return string
local function sanitize_multipart_value(value)
    return tostring(value):gsub("[\r\n\"]", "_")
end

---@param path string
---@return string
local function basename(path)
    return tostring(path):match("([^/\\]+)$") or tostring(path)
end

-- Builds a `multipart/form-data` body that streams the file from disk
-- instead of reading it into memory, which matters on devices where a
-- book is far larger than the memory the plugin should be using.
---@param fields { [string]: string }
---@param file_field string
---@param file_path string
---@return table | nil body
---@return string | nil error_message
local function multipart_body(fields, file_field, file_path)
    local file, file_error = io.open(file_path, "rb")

    if not file then
        return nil, file_error or "Unable to open file"
    end

    local file_size = file:seek("end")
    file:seek("set")

    if file_size == nil then
        file:close()
        return nil, "Unable to measure file"
    end

    local boundary = "----grimmoryKOReader" ..
        tostring(os.time()) ..
        tostring(math.random(100000, 999999))

    local head = {}

    for name, value in pairs(fields) do
        table.insert(head, "--" .. boundary .. "\r\n")
        table.insert(
            head,
            "Content-Disposition: form-data; name=\"" ..
                sanitize_multipart_value(name) .. "\"\r\n\r\n"
        )
        table.insert(head, tostring(value) .. "\r\n")
    end

    table.insert(head, "--" .. boundary .. "\r\n")
    table.insert(
        head,
        "Content-Disposition: form-data; name=\"" ..
            sanitize_multipart_value(file_field) .. "\"; filename=\"" ..
            sanitize_multipart_value(basename(file_path)) .. "\"\r\n"
    )
    -- Grimmory decides the format from the file extension, so the part
    -- type only has to be something binary-safe.
    table.insert(head, "Content-Type: application/octet-stream\r\n\r\n")

    local head_text = table.concat(head)
    local tail_text = "\r\n--" .. boundary .. "--\r\n"

    return {
        __raw_body = true,
        content_type = "multipart/form-data; boundary=" .. boundary,
        content_length = #head_text + file_size + #tail_text,
        source = ltn12.source.cat(
            ltn12.source.string(head_text),
            ltn12.source.file(file),
            ltn12.source.string(tail_text)
        ),
        -- `ltn12.source.file` closes the handle once it has been read to
        -- the end, but a request that is never sent leaves it open.
        close = function()
            pcall(function() file:close() end)
        end,
    }
end

---@class GrimmoryAPI
---@field settings GrimmorySettings
---@field private cached_access_token string
---@field private cached_refresh_token string
---@field private cached_token_expiry number
local GrimmoryAPI = {}

function GrimmoryAPI:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    o:init()
    return o
end

function GrimmoryAPI:init()
    -- TODO: Watch base URI / username / password fields to reset access token

    self.cached_access_token = nil
    self.cached_refresh_token = nil
    self.cached_token_expiry = 0
end

-- Grimmory rotates the refresh token on every use and revokes the
-- previous one, so the new token has to replace the stored copy right
-- away or the session is lost.
---@param refresh_token string | nil
function GrimmoryAPI:onSignedIn(refresh_token)
    self.settings:setRefreshToken(refresh_token)
end

function GrimmoryAPI:onSignedOut()
    self.cached_token_expiry = 0
    self.cached_refresh_token = nil
    self.cached_access_token = nil

    self.settings:clearRefreshToken()
end

-- Syncs run in a forked subprocess, so the token this process cached may
-- already have been rotated and revoked by another one.  The stored copy
-- is therefore preferred whenever a new access token is needed.
function GrimmoryAPI:reloadStoredSession()
    local refresh_token = self.settings:getRefreshToken()

    if refresh_token ~= "" then
        self.cached_refresh_token = refresh_token
    end
end

-- Whether syncing is blocked until the user signs in again.  This is
-- answered by what is stored rather than by what this process has seen,
-- because a sync failure happens in a subprocess and a network failure
-- says nothing about the credentials.
---@return boolean
function GrimmoryAPI:requiresSignIn()
    return
        self.settings:getRefreshToken() == "" and
        self.settings:getPassword() == ""
end

function GrimmoryAPI:getUri(path)
    local base_uri = self.settings:getBaseUri():gsub("/+$", "")

    return base_uri .. path
end

---@param refresh_token string
---@return boolean ok
---@return string | nil access_token
---@return string | nil refresh_token
---@return number expiry
---@return number code
function GrimmoryAPI:refreshToken(refresh_token)
    local uri = self:getUri("/api/v1/auth/refresh")

    local credentials = {
        refreshToken = refresh_token,
    }

    local ok, code, body = self:rawRequest("POST", uri, credentials)

    if not ok or not body then
        return false, nil, nil, 0, tonumber(code) or 0
    end

    local access_token = from_json_string(body["accessToken"])
    local new_refresh_token = from_json_string(body["refreshToken"])
    local expires = from_json_number(body["expires"])

    return ok, access_token, new_refresh_token, expires, tonumber(code) or 0
end

---@param base_uri string
---@param username string
---@param password string
---@return boolean ok
---@return string | nil access_token
---@return string | nil refresh_token
---@return number expiry
function GrimmoryAPI:getToken(base_uri, username, password)
    local uri = base_uri .. "/api/v1/auth/login"

    local credentials = {
        username = username,
        password = password,
    }

    local ok, _, body = self:rawRequest("POST", uri, credentials)

    if not ok or not body then
        if type(body) == "string" then
            logger:err("Unable to get refresh token:", body)
            return false, body, body, 0
        else
            logger:err("Unable to get refresh token:", "Unknown Error")
            return false, nil, nil, 0
        end
    end

    local access_token = from_json_string(body["accessToken"])
    local refresh_token = from_json_string(body["refreshToken"])
    local expires = from_json_number(body["expires"])

    return ok, access_token, refresh_token, expires
end


function GrimmoryAPI:rawRequest(method, uri, data, headers, sink)
    headers = headers or {}

    headers["User-Agent"] = getUserAgent()

    for key, value in pairs(self.settings:getExtraHeaders()) do
        headers[key] = value
    end

    local client
    if uri:match("^http:") then
        client = http
    elseif uri:match("^https:") then
        client = https
    else
        return false, 0, "unknown url scheme"
    end

    local source = nil

    if data then
        if type(data) == "table" and data.__raw_body then
            -- A body that is not JSON (a file upload) describes its own
            -- type and length.
            headers["Content-Type"] = data.content_type
            headers["Content-Length"] = data.content_length

            source = data.source
        else
            local body = json.encode(data)

            headers["Content-Type"] = "application/json"
            headers["Content-Length"] = string.len(body)

            source = ltn12.source.string(body)
        end
    end

    local response_table = {}
    if sink == nil then
        sink = ltn12.sink.table(response_table)
    end
    local _, code, _ = client.request({
        url = uri,
        method = method,
        headers = headers,
        source = source,
        sink = sink,
    })

    local response_text = table.concat(response_table)
    local response = response_text

    if response_text ~= "" then
        local success, decodedResponse = pcall(json.decode, response_text, json.decode.simple)
        if success then
            response = decodedResponse
        else
            logger:warn("Failed to parse JSON:", response_text)
        end
    end

    if type(code) ~= "number" then
        logger:err("Non-numeric response code received:", tostring(code))
        return false, 0, tostring(code)
    end

    if code >= 400 then
        logger:dbg("Grimmory Connector Request Error", method, uri, code, response)
        if type(response) == "table" then
            if response.message then
                response = response.message
            elseif response.error then
                response = response.error
            end
        end

        return false, code, response
    end

    return true, code, response
end

function GrimmoryAPI:request(method, path, data, headers, sink)
    headers = headers or {}

    local uri = self:getUri(path)

    if self.cached_token_expiry <= os.time() then
        -- A new access token is about to be needed, so pick up any token
        -- that another process rotated in the meantime.
        self:reloadStoredSession()
    end

    if self.cached_refresh_token ~= nil and self.cached_token_expiry <= os.time() then
        -- If token exists but is expired, try to refresh

        local refresk_token_ok, access_token, refresh_token, expiration, code = self:refreshToken(
            self.cached_refresh_token
        )

        if refresk_token_ok and access_token and refresh_token then
            self.cached_token_expiry = os.time() + (expiration or 3600)
            self.cached_refresh_token = refresh_token
            self.cached_access_token = access_token

            self:onSignedIn(refresh_token)
        elseif code == 401 or code == 403 then
            -- The token really is gone; fall through and try to sign in
            -- again with whatever credentials are left.
            logger:warn("Refresh token was rejected, signing out")
            self:onSignedOut()
        else
            -- A timeout, a proxy error or an unreachable server says
            -- nothing about the token, so it is kept for the next try.
            logger:err("Unable to refresh the access token, code:", code)

            return false, code, "Could not refresh access token"
        end
    end

    if self.cached_access_token == nil then
        local access_token_ok, access_token, refresh_token, expiration = self:getToken(
            self.settings:getBaseUri(),
            self.settings:getUsername(),
            self.settings:getPassword()
        )

        if not access_token_ok or not access_token or not refresh_token then
            -- There is nothing left to try here; `requiresSignIn` tells
            -- the user whether that is because of their credentials.
            return false, 0, "Could not get access token"
        end

        -- Default expiration to 2 minutes if it's not defined.
        -- For Grimmory this is "safe" as we usually default to 7200
        self.cached_token_expiry = os.time() + (expiration or 3600)
        self.cached_refresh_token = refresh_token
        self.cached_access_token = access_token

        self:onSignedIn(refresh_token)
    end

    if self.cached_access_token then
        headers["Authorization"] = "Bearer " .. self.cached_access_token
    end

    local ok, code, response = self:rawRequest(method, uri, data, headers, sink)

    if code == 401 then
        logger:warn("Token expired or was otherwise invalid")
        -- Only the access token is known to be bad; the refresh token
        -- gets a chance to mint a new one on the next request.
        self.cached_token_expiry = 0
        self.cached_access_token = nil
    end


    return ok, code, response
end

-- Exchanges a password for tokens so it never has to be written to disk.
---@param username string
---@param password string
---@return boolean ok
---@return string | nil message
function GrimmoryAPI:signIn(username, password)
    local ok, access_token, refresh_token, expiration = self:getToken(
        self.settings:getBaseUri(),
        username,
        password
    )

    if not ok or not access_token or not refresh_token then
        return false, type(access_token) == "string" and access_token or nil
    end

    self.cached_token_expiry = os.time() + (expiration or 3600)
    self.cached_refresh_token = refresh_token
    self.cached_access_token = access_token

    self:onSignedIn(refresh_token)

    -- The session now lives in the refresh token, so a password left over
    -- from an older version of the plugin can go.  This only happens here,
    -- in the foreground, because a sync runs in a subprocess whose copy of
    -- the settings would take the rest of the file back in time with it.
    self.settings:clearPassword()

    return true, nil
end

function GrimmoryAPI:testConnection(base_uri, username, password)
    base_uri = base_uri:gsub("/+$", "")

    if password == nil or password == "" then
        -- Nothing was typed, so the stored session is what gets tested.
        -- It was issued for one server and user, and says nothing about
        -- any other.
        if
            base_uri ~= self.settings:getBaseUri() or
            username ~= self.settings:getUsername()
        then
            return false, _("Enter a password to test a different server or user")
        end

        if self:requiresSignIn() then
            return false, _("Enter a password to sign in")
        end

        return self:getServerVersion()
    end

    local access_token_ok, access_token = self:getToken(
        base_uri,
        username,
        password
    )

    if not access_token_ok then
        return false, access_token
    end

    local headers = {}

    if access_token then
        headers["Authorization"] = "Bearer " .. access_token
    end

    local ok, _, body = self:rawRequest(
        "GET",
        base_uri .. "/api/v1/version",
        nil,
        headers
    )

    if not ok then
        return false, body
    end

    return ok, from_json_string(body["current"])
end

---@return boolean ok
---@return string | nil currnet_version
function GrimmoryAPI:getServerVersion()
    local ok, _, body = self:request(
        "GET",
        "/api/v1/version"
    )

    if not ok then
        if body then
            return false, tostring(body)
        else
            return false, nil
        end
    end

    return ok, from_json_string(body["current"])
end

---@return boolean ok
---@return Book[] | string page_books
---@return number total_count
function GrimmoryAPI:getBooksPage(page_number, query)
    local path = "/api/v1/books/page?sort=addedOn&page=" .. tostring(page_number or 0)

    if query ~= nil and query ~= "" then
        path = path .. "&query=" .. url_escape(query)
    end

    local ok, _, body = self:request(
        "GET",
        path
    )

    if not ok or type(body) == "string" then
        logger:err("Could not get books", body)
        return ok, body, 0
    end

    local books = {}

    if type(body.content) == "table" then
        for _, raw_book in ipairs(body.content) do
            table.insert(books, parse_book(raw_book))
        end
    end

    local total_count = 0
    if type(body.page) == "table" and type(body.page.totalElements) == "number" then
        total_count = body.page.totalElements
    end

    return ok, books, total_count
end

---@return (fun(): (Book | nil, integer, integer))
function GrimmoryAPI:getBooks(with_properties)
    if with_properties then
        local ok, books = self:getBooksWithProperties()
        if ok then
            local index = 0
            return function()
                index = index + 1
                return books[index], index, #books
            end
        end
    end

    local page = 0
    local batch_index = 0
    local book_index = 0

    local books_ok, books_batch, total_books = self:getBooksPage(page)

    if not books_ok then
        logger:err("Unable to read books:", books_batch)
        return function()
            error("Unable to read books")
        end
    end

    return function ()
        if type(books_batch) ~= "table" or #books_batch == 0 then
            -- Done iterating
            return nil, book_index, total_books
        end

        if batch_index >= #books_batch then
            -- If current_index is past the current batch
            local new_books_ok, new_books_batch, new_total_books = self:getBooksPage(page + 1)

            if not new_books_ok then
                logger:err("Unable to read books:", new_books_batch)
                error("Unable to read books")
            end

            page = page + 1
            batch_index = 0
            books_batch = new_books_batch
            total_books = new_total_books

            if type(books_batch) ~= "table" or #books_batch == 0 then
                -- Done iterating
                return nil, book_index, total_books
            end
        end

        batch_index = batch_index + 1
        book_index = book_index + 1

        return books_batch[batch_index], book_index, total_books
    end

end

local function metadata_text(value)
    return type(value) == "string" and value:match("%S") and value or nil
end

local function append_metadata_values(values, result, seen)
    if type(values) ~= "table" then
        return
    end

    for _, value in ipairs(values) do
        local text = metadata_text(value)
        if text and not seen[text] then
            seen[text] = true
            table.insert(result, text)
        end
    end
end

local function join_metadata_values(...)
    local result, seen = {}, {}
    for index = 1, select("#", ...) do
        append_metadata_values(select(index, ...), result, seen)
    end
    return #result > 0 and table.concat(result, "\n") or nil
end

local function parse_book_properties(metadata)
    return {
        title = metadata_text(metadata.title),
        authors = join_metadata_values(metadata.authors),
        series = metadata_text(metadata.seriesName),
        series_index = from_json_number(metadata.seriesNumber),
        language = metadata_text(metadata.language),
        keywords = join_metadata_values(metadata.categories, metadata.tags),
        description = metadata_text(metadata.description),
    }
end

function GrimmoryAPI:getBooksWithProperties()
    local ok, _, body = self:request("GET", "/api/v1/books?withDescription=true&stripForListView=false")
    if not ok or type(body) ~= "table" or (next(body) ~= nil and body[1] == nil) then
        logger:warn("Bulk book metadata unavailable; using paginated catalog and individual details")
        return false
    end

    local books = {}
    for _, raw_book in ipairs(body) do
        if type(raw_book) ~= "table" or from_json_number(raw_book.id) == nil then
            return false
        end
        local book = parse_book(raw_book)
        if type(raw_book.metadata) == "table" then
            book.properties = parse_book_properties(raw_book.metadata)
        end
        table.insert(books, book)
    end
    return true, books
end

function GrimmoryAPI:getBookProperties(book_id)
    local ok, code, body = self:request("GET", "/api/v1/books/" .. book_id .. "?withDescription=true")
    if not ok then
        return false, "Could not fetch Grimmory book details (status: " .. tostring(code) .. ")"
    end
    if type(body) ~= "table" or from_json_number(body.id) ~= book_id then
        return false, "Invalid Grimmory book details response"
    end

    local metadata = body.metadata
    if metadata == nil then
        return true, {}
    elseif type(metadata) ~= "table" then
        return false, "Invalid Grimmory book metadata"
    end

    return true, parse_book_properties(metadata)
end

function GrimmoryAPI:downloadBook(book_id, destination_path)
    local path = "/api/v1/books/" .. tonumber(book_id) .. "/download"

    local destination_file, file_error = io.open(destination_path, "wb")
    if not destination_file then
        return false, file_error or "Unknown error opening file"
    end

    local sink = ltn12.sink.file(destination_file)

    local ok, code, message = self:request("GET", path, nil, nil, sink)

    if not ok then
        os.remove(destination_path)

        if not message then
            message = "HTTP Error: " .. tostring(code)
        end

        return false, message
    end

    return true, destination_path
end

function GrimmoryAPI:getShelves()
    local ok, _, body = self:request(
        "GET",
        "/api/v1/shelves"
    )

    if not ok then
        logger:err("Could not get shelves", body)
        return false, body
    end

    local shelves = {}
    for _, body_shelf in ipairs(body) do
        local shelf = {
            id = from_json_number(body_shelf.id),
            name = from_json_string(body_shelf.name),
        }

        table.insert(shelves, shelf)
    end

    return ok, shelves
end

---@class GrimmoryLibraryPath
---@field id number
---@field path string

---@class GrimmoryLibrary
---@field id number
---@field name string
---@field paths GrimmoryLibraryPath[]

---@return boolean ok
---@return GrimmoryLibrary[] | string libraries
function GrimmoryAPI:getLibraries()
    local ok, _, body = self:request(
        "GET",
        "/api/v1/libraries"
    )

    if not ok or type(body) ~= "table" then
        logger:err("Could not get libraries", body)
        return false, body
    end

    local libraries = {}

    for _, body_library in ipairs(body) do
        local paths = {}

        for _, body_path in ipairs(body_library.paths or {}) do
            table.insert(paths, {
                id = from_json_number(body_path.id),
                path = from_json_string(body_path.path),
            })
        end

        table.insert(libraries, {
            id = from_json_number(body_library.id),
            name = from_json_string(body_library.name),
            paths = paths,
        })
    end

    return true, libraries
end

-- Grimmory only turns a file into a book when its watcher sees the file
-- arrive, so a file that is already on disk stays invisible until the
-- library is rescanned.  A rescan is what picks those leftovers up.
---@param library_id number
---@return boolean ok
---@return string | nil message
function GrimmoryAPI:refreshLibrary(library_id)
    local ok, code, body = self:request(
        "PUT",
        "/api/v1/libraries/" .. tostring(library_id) .. "/refresh"
    )

    if not ok then
        logger:err("Unable to refresh library:", library_id, "-", body)

        if type(body) == "string" then
            return false, body
        end

        return false, "HTTP Error: " .. tostring(code)
    end

    return true, nil
end

-- Uploads a book file into a library path.  Grimmory answers as soon as
-- the file has been stored; the book itself only shows up once the
-- server has processed it, so callers have to look it up afterwards.
---@param file_path string
---@param library_id number
---@param path_id number
---@return boolean ok
---@return number code
---@return string | nil message
function GrimmoryAPI:uploadBook(file_path, library_id, path_id)
    local body, body_error = multipart_body(
        {
            libraryId = tostring(library_id),
            pathId = tostring(path_id),
        },
        "file",
        file_path
    )

    if body == nil then
        logger:err("Unable to read book for upload:", file_path, "-", body_error)
        return false, 0, body_error
    end

    local ok, code, response = self:request(
        "POST",
        "/api/v1/files/upload",
        body
    )

    body.close()

    if not ok then
        logger:err("Unable to upload book:", file_path, "-", response)

        if type(response) == "string" then
            return false, code, response
        end

        return false, code, "HTTP Error: " .. tostring(code)
    end

    return true, code, nil
end

---@param value string | nil
---@return string | nil
local function normalize_for_match(value)
    if type(value) ~= "string" or value == "" then
        return nil
    end

    return value:lower()
end

---@param filename string | nil
---@return string | nil
local function strip_extension(filename)
    if type(filename) ~= "string" or filename == "" then
        return nil
    end

    return (filename:gsub("%.[^%.]+$", ""))
end

-- Grimmory has no way to look a book up by its file name, and it renames
-- an uploaded file to match the library's naming pattern, so the book is
-- searched for by title with the file name only used to confirm a match.
-- When `strict` is set, the title has to line up, which is what tells an
-- upload that was refused as a duplicate apart from an unrelated book
-- that merely ended up with the same file name on the server.  The file
-- name alone is not enough in that case, and it cannot be required
-- either because the server renames what it stores.
---@param title string | nil
---@param filename string | nil
---@param strict boolean | nil
---@return boolean ok
---@return Book | nil book
function GrimmoryAPI:findBook(title, filename, strict)
    local queries = {}

    if title ~= nil and title ~= "" then
        table.insert(queries, title)
    end

    local filename_title = strip_extension(filename)
    if filename_title ~= nil and filename_title ~= "" and filename_title ~= title then
        table.insert(queries, filename_title)
    end

    if #queries == 0 then
        return false, nil
    end

    local known_title = normalize_for_match(title)
    local wanted_title = known_title or normalize_for_match(filename_title)
    local wanted_filename = normalize_for_match(filename)

    for _, query in ipairs(queries) do
        local ok, books = self:getBooksPage(0, query)

        if not ok or type(books) ~= "table" then
            return false, nil
        end

        for _, book in ipairs(books) do
            local book_filename = nil
            if book.primary_file ~= nil then
                book_filename = normalize_for_match(book.primary_file.filename)
            end

            local book_title = normalize_for_match(book.metadata.title)

            local filename_matches = wanted_filename ~= nil and book_filename == wanted_filename
            local title_matches = wanted_title ~= nil and book_title == wanted_title

            if strict then
                -- The stored file name is whatever the library naming
                -- pattern produced, so only the title can confirm that
                -- the refused upload is this very book.  Without a title
                -- of its own the file name is all there is to go on.
                if title_matches or (known_title == nil and filename_matches) then
                    return true, book
                end
            elseif filename_matches or title_matches then
                return true, book
            end
        end
    end

    return true, nil
end

---@param book_ids number[]
---@param shelves_to_assign number[]
---@param shelves_to_unassign number[] | nil
---@return boolean ok
---@return string | nil message
function GrimmoryAPI:assignShelves(book_ids, shelves_to_assign, shelves_to_unassign)
    local request = {
        bookIds = book_ids,
        shelvesToAssign = shelves_to_assign,
        shelvesToUnassign = shelves_to_unassign or {},
    }

    local ok, _, body = self:request(
        "POST",
        "/api/v1/books/shelves",
        request
    )

    if not ok then
        logger:err("Unable to assign shelves", body)
        return false, type(body) == "string" and body or nil
    end

    return true, nil
end

---@param book_id number
---@param start_time number
---@param end_time number
---@param start_progress number
---@param end_progress number
---@param start_location string | nil
---@param end_location string | nil
---@param book_type GrimmoryBookType | nil
---@return boolean ok
---@return any body
---@return number code
function GrimmoryAPI:recordSession(
    book_id,
    start_time,
    end_time,
    start_progress,
    end_progress,
    start_location,
    end_location,
    book_type
)
    local duration_seconds = end_time - start_time
    local progress_delta = math.max(0, end_progress - start_progress)

    local request = {
        bookId = book_id,
        -- bookType is optional server side, so it's only sent when the
        -- book's type is known to Grimmory.
        bookType = book_type,
        startTime = to_iso8601(start_time),
        endTime = to_iso8601(end_time),
        durationSeconds = duration_seconds,
        durationFormatted = to_duration_formatted(duration_seconds),
        startProgress = start_progress,
        endProgress = end_progress,
        progressDelta = progress_delta,
        startLocation = truncate_location(start_location),
        endLocation = truncate_location(end_location),
    }

    local ok, code, body = self:request(
        "POST",
        "/api/v1/reading-sessions",
        request
    )

    if not ok then
        logger:err("Unable to record session", body)
    end

    return ok, body, code
end

-- Grimmory doesn't deduplicate reading sessions, so a session that may
-- have been delivered is looked up before it's recorded again.  The
-- endpoint has no time filter, so the pages are walked until the session
-- shows up or the book runs out of sessions.
local SESSION_PAGE_SIZE = 100

-- A book with more sessions than this has other problems; the cap only
-- exists so a misbehaving server can't spin forever.
local MAX_SESSION_PAGES = 100

---@param body table
---@return number | nil total_pages
local function get_total_pages(body)
    if type(body["page"]) == "table" then
        return from_json_number(body["page"]["totalPages"])
    end

    return from_json_number(body["totalPages"])
end

---@param book_id number
---@param start_time number
---@param duration_seconds number
---@return boolean ok
---@return boolean found
function GrimmoryAPI:hasRecordedSession(book_id, start_time, duration_seconds)
    local page = 0

    while page < MAX_SESSION_PAGES do
        local ok, _, body = self:request(
            "GET",
            "/api/v1/reading-sessions/book/" .. tonumber(book_id) ..
                "?page=" .. tostring(page) ..
                "&size=" .. tostring(SESSION_PAGE_SIZE)
        )

        if not ok or type(body) ~= "table" then
            logger:err("Unable to read recorded sessions", body)
            return false, false
        end

        local sessions = body["content"] or {}

        for _, session in ipairs(sessions) do
            -- Timestamps are compared as instants rather than strings so
            -- the server is free to format them differently.
            if
                from_json_iso8601(session["startTime"]) == start_time and
                from_json_number(session["durationSeconds"]) == duration_seconds
            then
                return true, true
            end
        end

        if #sessions < SESSION_PAGE_SIZE then
            -- A short page is the last page.
            return true, false
        end

        local total_pages = get_total_pages(body)

        if total_pages ~= nil and page + 1 >= total_pages then
            return true, false
        end

        page = page + 1
    end

    logger:warn("Gave up looking for a recorded session for book:", book_id)
    return false, false
end

function GrimmoryAPI:getKoreaderSync()
    local ok, _, body = self:request(
        "GET",
        "/api/v1/koreader-users/me"
    )

    if not ok or not body then
        logger:err("Could not get koreader sync status", body)
        return false, nil
    end

    return true, from_json_bool(body["syncEnabled"])
end

---@param enabled boolean
function GrimmoryAPI:setKoreaderSync(enabled)
    local ok, _, body = self:request(
        "PATCH",
        "/api/v1/koreader-users/me/sync?enabled=" .. tostring(enabled)
    )

    if not ok then
        logger:err("Could not set koreader sync status", body)
        return false, body
    end

    return true, nil
end

---@return boolean ok
---@return string | nil auth_id
---@return string | nil auth_secret
function GrimmoryAPI:getKoreaderCredentials()
    local ok, _, body = self:request(
        "GET",
        "/api/v1/koreader-users/me"
    )

    if not ok or not body then
        logger:err("Could not get koreader credentials", body)
        return false, nil, nil
    end

    return true, from_json_string(body["username"]), from_json_string(body["password"])
end

function GrimmoryAPI:setKoreaderCredentials(auth_key, auth_secret)
    local request = {
        username = auth_key,
        password = auth_secret,
    }

    local ok, _, body = self:request(
        "PUT",
        "/api/v1/koreader-users/me",
        request
    )

    if not ok or not body then
        return false
    end

    return true
end

function GrimmoryAPI:pushReadingProgress(
    username,
    auth_key,
    device,
    device_id,
    book_md5,
    timestamp,
    percentage,
    location
)
    local request = {
        document = book_md5,
        timestamp = timestamp,
        percentage = percentage,
        progress = location,
        device = device,
        device_id = device_id,
    }

    local headers = {
        ["x-auth-user"] = username,
        ["x-auth-key"] = auth_key,
    }

    local ok, _, body = self:request(
        "PUT",
        "/api/koreader/syncs/progress",
        request,
        headers
    )

    if not ok then
        logger:err("Unable to push progress for book:", book_md5, "-", body)
        return false, body
    end

    return ok, nil
end

---@param username string
---@param auth_key string
---@param book_md5 string
function GrimmoryAPI:getReadingProgress(username, auth_key, book_md5)
    local headers = {
        ["x-auth-user"] = username,
        ["x-auth-key"] = auth_key,
    }

    local ok, code, body = self:request(
        "GET",
        "/api/koreader/syncs/progress/" .. book_md5,
        nil,
        headers
    )

    if code == 404 then
        -- With a 404 we can just say there's no progress
        return true, nil
    end

    if not ok or not body or type(body) == "string" then
        logger:err("Unable to read progress for book:", book_md5, "-", body)
        return false, nil
    end

    local progress = {
        timestamp = from_json_number(body.timestamp),
        document = from_json_string(body.document),
        percentage = from_json_number(body.percentage),
        progress = from_json_string(body.progress),
        device = from_json_string(body.device),
        device_id = from_json_string(body.device_id),
    }

    return ok, progress
end

---@param book_id number
---@return boolean ok
---@return GrimmoryAnnotation[] annotations
function GrimmoryAPI:getAnnotations(book_id)
    local ok, _, body = self:request(
        "GET",
        "/api/v1/annotations/book/" .. tostring(book_id)
    )

    if not ok or not body or type(body) == "string" then
        logger:err("Unable to read annotations for book:", book_id, "-", body)
        return false, {}
    end

    local annotations = {}

    for _, raw_annotation in ipairs(body) do
        ---@type GrimmoryAnnotation
        local annotation = {
            id = from_json_number(raw_annotation.id) or 0,
            book_id = from_json_number(raw_annotation.bookId) or 0,
            created_at = from_json_iso8601(raw_annotation.createdAt),
            updated_at = from_json_iso8601(raw_annotation.updatedAt),
            cfi = from_json_string(raw_annotation.cfi),
            text = from_json_string(raw_annotation.text),
            note = from_json_string(raw_annotation.note),
            chapter = from_json_string(raw_annotation.chapterTitle),
            color = from_json_string(raw_annotation.color),
            style = from_json_string(raw_annotation.style),
        }

        table.insert(annotations, annotation)
    end

    return ok, annotations
end

---@param book_id number
---@param cfi string
---@param chapter_title string
---@param text string
---@param color string
---@param style string
---@param note string | nil
function GrimmoryAPI:createAnnotation(
    book_id,
    cfi,
    chapter_title,
    text,
    color,
    style,
    note
)
    local request = {
        bookId = book_id,
        cfi = cfi,
        chapterTitle = chapter_title,
        text = text,
        color = color,
        style = style,
        note = note,
    }

    local ok, _, body = self:request(
        "POST",
        "/api/v1/annotations",
        request
    )

    if not ok then
        logger:err("Unable to push annotation", body)
        return false, nil
    end

    return ok, body
end

---@param annotation_id number
function GrimmoryAPI:deleteAnnotation(
    annotation_id
)
    local ok, code, body = self:request(
        "DELETE",
        "/api/v1/annotations/" .. annotation_id
    )

    if not ok and code ~= 404 then
        logger:err("Unable to delete annotation", body)
        return false
    end

    return true

end

---@param annotation_id number
---@param color string
---@param style string
---@param note string | nil
function GrimmoryAPI:updateAnnotation(
    annotation_id,
    color,
    style,
    note
)
    local request = {
        color = color,
        style = style,
        note = note,
    }

    local ok, _, body = self:request(
        "PUT",
        "/api/v1/annotations/" .. annotation_id,
        request
    )

    if not ok then
        logger:err("Unable to update annotation", body)
        return false
    end

    return ok
end

return GrimmoryAPI
