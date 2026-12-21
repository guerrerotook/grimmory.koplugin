local function make_plugin(save_properties)
    local invalidated = {}
    local reset = {}
    local pending = {}
    local settings_init_count = 0
    local noop = function() end
    local modules = {
        gettext = function(text) return text end,
        ["ffi/util"] = { template = function(text) return text end },
        ["ui/widget/container/widgetcontainer"] = {
            extend = function(_, plugin) return plugin end,
        },
        ["grimmory/logger"] = {
            new = function()
                return { info = noop, warn = noop, err = noop, dbg = noop }
            end,
        },
        ["ui/uimanager"] = {
            nextTick = function(_, callback) table.insert(pending, callback) end,
            broadcastEvent = function(_, event)
                if event.name == "InvalidateMetadataCache" then
                    table.insert(invalidated, event.path)
                end
            end,
        },
        ["ui/event"] = {
            new = function(_, name, path) return { name = name, path = path } end,
        },
        readcollection = { _read = noop },
    }
    local environment = setmetatable({
        require = function(name) return modules[name] or {} end,
    }, { __index = _G })
    local chunk = assert(loadfile("grimmory.koplugin/main.lua"))
    if setfenv then
        setfenv(chunk, environment)
    else
        chunk = assert(loadfile("grimmory.koplugin/main.lua", "t", environment))
    end
    local plugin = chunk()
    local function synchronize(_, shelves_or_callback, callback)
        callback = callback or shelves_or_callback
        callback({
            state = "metadata-properties",
            book_path = "/books/book.epub",
            properties = { title = "Catalog title" },
        })
        return { downloaded = 0, existing = 1, failed = 0, shelf_errors = 0 }
    end
    plugin.isReadyToSync = function() return true end
    plugin.isWifiConnected = function() return true end
    plugin.refreshUI = noop
    plugin.settings = {
        init = function() settings_init_count = settings_init_count + 1 end,
        getSyncEnableWifi = function() return false end,
    }
    plugin.menu = { onGrimmorySyncStart = noop, onGrimmorySyncComplete = noop }
    plugin.dialog_manager = {
        toast = noop,
        showProgressDialog = function() return noop, noop end,
    }
    plugin.doc_metadata = { setBookProperties = save_properties }
    plugin.synchronizer = { synchronizeAll = synchronize, downloadShelves = synchronize }
    plugin.ui = {
        file_chooser = {
            resetBookInfoCache = function(path) table.insert(reset, path) end,
        },
    }
    plugin.executor = {
        background = function(_, callback)
            callback(function(work, progress) return true, work(progress) end, noop)
            local callbacks = pending
            pending = {}
            for _, next_tick in ipairs(callbacks) do
                next_tick()
            end
        end,
    }
    return plugin, invalidated, reset, function() return settings_init_count end
end

describe("Grimmory metadata cache invalidation", function()
    it("routes quick sync without running full sync or reloading the document", function()
        local plugin, _, _, get_settings_init_count =
            make_plugin(function() error("Unexpected metadata write") end)
        local called = false
        plugin.synchronizer.synchronizeAll = function() error("Unexpected full sync") end
        plugin.synchronizer.synchronizeQuick = function()
            called = true
        end
        plugin.refreshUI = function() error("Unexpected document reload") end

        plugin:onGrimmoryQuickSync(true)

        assert(called)
        assert(get_settings_init_count() == 1)
    end)

    it("reloads settings after a quick sync failure", function()
        local plugin, _, _, get_settings_init_count =
            make_plugin(function() return true, false end)
        plugin.synchronizer.synchronizeQuick = function() end
        plugin.executor.background = function(_, callback)
            callback(function() return false, "download failed" end, function() end)
        end

        plugin:onGrimmoryQuickSync(false)

        assert(get_settings_init_count() == 1)
    end)

    for _, workflow in ipairs({ "onGrimmorySync", "onGrimmoryBatchDownload" }) do
        describe(workflow, function()
            it("keeps cached titles and covers when metadata is unchanged", function()
                local plugin, invalidated, reset = make_plugin(function() return true, false end)

                plugin[workflow](plugin)

                assert(#invalidated == 0)
                assert(#reset == 0)
            end)

            it("invalidates changed metadata only once across repeated syncs", function()
                local changed = true
                local plugin, invalidated, reset = make_plugin(function(_, path, properties)
                    assert(path == "/books/book.epub")
                    assert(properties.title == "Catalog title")
                    return true, changed
                end)

                plugin[workflow](plugin)
                assert(#invalidated == 1)
                assert(invalidated[1] == "/books/book.epub")
                assert(#reset == 1)
                assert(reset[1] == "/books/book.epub")

                changed = false
                plugin[workflow](plugin)
                assert(#invalidated == 1)
                assert(#reset == 1)
            end)

            it("keeps the cache when saving metadata fails", function()
                local plugin, invalidated, reset = make_plugin(function() return false, "write failed" end)

                plugin[workflow](plugin)

                assert(#invalidated == 0)
                assert(#reset == 0)
            end)

            it("keeps the cache when saving metadata raises an error", function()
                local plugin, invalidated, reset = make_plugin(function() error("write failed") end)

                plugin[workflow](plugin)

                assert(#invalidated == 0)
                assert(#reset == 0)
            end)
        end)
    end
end)