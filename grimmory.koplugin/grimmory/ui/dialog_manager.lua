local _ = require("gettext")
local T = require("ffi/util").template

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local UIManager = require("ui/uimanager")
local PathChooser = require("ui/widget/pathchooser")
local ProgressbarDialog = require("ui/widget/progressbardialog")

local GrimmoryUpload = require("grimmory/upload")
local GrimmoryLogger = require("grimmory/logger")

local logger = GrimmoryLogger:new()

---@class DialogManager
---@field settings GrimmorySettings
---@field api GrimmoryAPI
---@field executor GrimmoryExecutor
---@field updater GrimmorySelfUpdater
---@field reading_progress_manager ReadingProgressManager
---@field on_batch_download function
local DialogManager = {}

function DialogManager:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function DialogManager:toast(text, timeout)
    if self.info_message then
        UIManager:close(self.info_message)
    end

    if timeout == nil then
        timeout = 2
    elseif timeout <= 0 then
        timeout = nil
    end

    local info_message = InfoMessage:new({
        text = text,
        timeout = timeout,
    })

    UIManager:show(info_message)
    self.info_message = info_message

    return function() UIManager:close(info_message) end
end

function DialogManager:showConnectionSettings()
    local dialog
    dialog = MultiInputDialog:new({
        title = _("Grimmory Connection"),
        fields = {
            {
                text = self.settings:getBaseUri(),
                description = _("Server URL"),
                hint = _("http://example.com:port"),
            },
            {
                text = self.settings:getUsername(),
                description = _("Username"),
            },
            {
                -- The password is exchanged for a token on sign in and is
                -- never written to the settings file.
                text = "",
                description = _("Password (only used to sign in)"),
                text_type = "password",
            },
        },
        buttons = {
            {
            {
                text = _("Cancel"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("Test"),
                callback = function()
                    local fields = dialog:getFields()

                    local ok, version = self.api:testConnection(
                        fields[1],
                        fields[2],
                        fields[3]
                    )

                    if ok then
                        self:toast(T(_("Connection successful\nGrimmory (%1)"), tostring(version)))
                    else
                        self:toast(T(_("Unable to connect to Grimmory\nError: %1"), tostring(version)))
                    end
                end,
            },
            {
                text = _("Apply"),
                callback = function()
                    local fields = dialog:getFields()

                    local previous_base_uri = self.settings:getBaseUri()
                    local previous_username = self.settings:getUsername()

                    self.settings:setBaseUri(fields[1])
                    self.settings:setUsername(fields[2])

                    if
                        previous_base_uri ~= self.settings:getBaseUri() or
                        previous_username ~= self.settings:getUsername()
                    then
                        -- Cached tokens belong to the previous server or
                        -- user, so they can't be reused.
                        self.api:onSignedOut()
                    end

                    local password = fields[3]

                    if password ~= nil and password ~= "" then
                        local ok, message = self.api:signIn(fields[2], password)

                        if ok then
                            self:toast(_("Signed in to Grimmory"))
                        else
                            self:toast(T(_("Unable to sign in to Grimmory\nError: %1"), tostring(message)))
                        end
                    end

                    UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))

                    UIManager:close(dialog)
                end,
            },
            },
        },
    })

    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function DialogManager:showTargetShelvesSettings()
    local dialog
    local ok, result = self.api:getShelves()

    if not ok or type(result) == "string" then
        logger:err("Something went wrong loading shelves", result)
        self:toast(T(_("Could not load shelves: %1"), result))
        return
    end

    local buttons = {
        {
            {
                text = _("Cancel Selection"),
                callback = function()
                    UIManager:close(dialog)
                end,
            }
        },
        {
            {
                text = _("All Shelves"),
                callback = function()
                    logger:dbg("Set target shelves to All Shelves")
                    self.settings:setDownloadTargetShelves({})

                    UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))

                    UIManager:close(dialog)
                end,
            }
        }
    }

    local shelfNameToId = {}

    for _, shelf in ipairs(result) do
        local shelfName = shelf.name
        local shelfId = shelf.id

        local uniqueShelfName = shelfName
        local uniqueShelfIndex = 0
        while shelfNameToId[uniqueShelfName] do
            uniqueShelfIndex = uniqueShelfIndex + 1
            uniqueShelfName = shelfName .. " " .. uniqueShelfIndex
        end

        table.insert(
            buttons,
            {
                {
                    text = uniqueShelfName,
                    callback = function()
                        logger:dbg("Set target shelves to shelf ID", shelfId)
                        self.settings:setDownloadTargetShelves({ { id = shelfId, name = uniqueShelfName } })

                        UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))

                        UIManager:close(dialog)
                    end
                }
            }
        )
    end

    dialog = ButtonDialog:new({
        title = _("Target Shelf"),
        buttons = buttons,
    })

    UIManager:show(dialog)
end

function DialogManager:showBatchDownloadShelves()
    self.executor:background(function(run)
        local request_ok, result = run(function()
            local ok, shelves = self.api:getShelves()
            return { ok = ok, shelves = shelves }
        end)

        if not request_ok or type(result) ~= "table" or not result.ok
            or type(result.shelves) ~= "table"
        then
            local shelves_error = type(result) == "table" and result.shelves or result
            logger:err("Something went wrong loading shelves for batch download", shelves_error)
            self:toast(T(_("Could not load shelves: %1"), shelves_error))
            return
        end

        self:showBatchDownloadShelvesFor(result.shelves)
    end, self.settings:getSyncEnableWifi())
end

function DialogManager:showBatchDownloadShelvesFor(shelves)
    local shelf_labels = {}
    local shelf_directories = {}
    local used_labels = {}
    local used_directories = {}
    local shelf_count = 0
    local unnamed_shelf_label = _("Unnamed Shelf")
    for _, shelf in ipairs(shelves) do
        if shelf.id ~= nil then
            shelf_count = shelf_count + 1
            local label = tostring(shelf.name or unnamed_shelf_label)
            local unique_label = label
            local suffix = 1
            while used_labels[unique_label:lower()] do
                suffix = suffix + 1
                unique_label = label .. " (" .. suffix .. ")"
            end
            used_labels[unique_label:lower()] = true
            shelf_labels[tostring(shelf.id)] = unique_label

            local directory_name = tostring(shelf.name or "")
                :gsub("[/\\:%*%?\"<>|%c]", "_")
                :gsub("^%s+", "")
                :gsub("%s+$", "")
                :gsub("[%. ]+$", "")
            if directory_name == "" or directory_name == "." or directory_name == ".." then
                directory_name = "shelf"
            end
            directory_name = directory_name .. " (" .. tostring(shelf.id) .. ")"

            local unique_directory = directory_name
            local directory_suffix = 1
            while used_directories[unique_directory:lower()] do
                directory_suffix = directory_suffix + 1
                unique_directory = directory_name .. " (" .. tostring(shelf.id) .. ")"
                if directory_suffix > 2 then
                    unique_directory = unique_directory .. " " .. directory_suffix
                end
            end
            used_directories[unique_directory:lower()] = true
            shelf_directories[tostring(shelf.id)] = unique_directory
        end
    end

    local selected = {}
    local dialog
    local show_selection

    show_selection = function()
        local selected_shelves = {}
        for _, shelf in ipairs(shelves) do
            if shelf.id ~= nil and selected[tostring(shelf.id)] then
                table.insert(selected_shelves, {
                    id = shelf.id,
                    name = shelf_labels[tostring(shelf.id)],
                    directory_name = shelf_directories[tostring(shelf.id)],
                })
            end
        end

        local buttons = {
            {
                {
                    text = T(_("Download Selected Shelves (%1)"), #selected_shelves),
                    callback = function()
                        if #selected_shelves == 0 then
                            self:toast(_("Select at least one shelf"))
                            return
                        end

                        UIManager:close(dialog)
                        if type(self.on_batch_download) ~= "function" then
                            logger:err("Batch download action is not configured")
                            self:toast(_("Unable to start batch download"))
                            return
                        end

                        self.on_batch_download(selected_shelves)
                    end,
                },
            },
            {
                {
                    text = _("Cancel"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
            },
        }

        for _, shelf in ipairs(shelves) do
            if shelf.id ~= nil then
                local shelf_id = tostring(shelf.id)
                local shelf_label = shelf_labels[shelf_id]
                local is_selected = selected[shelf_id] == true
                table.insert(buttons, {
                    {
                        text = (is_selected and "[x] " or "[ ] ") .. shelf_label,
                        callback = function()
                            UIManager:close(dialog)
                            selected[shelf_id] = not selected[shelf_id]
                            show_selection()
                        end,
                    },
                })
            end
        end

        dialog = ButtonDialog:new({
            title = _("Select Shelves to Download"),
            buttons = buttons,
        })

        UIManager:show(dialog)
    end

    if shelf_count == 0 then
        self:toast(_("No shelves are available to download"))
        return
    end

    show_selection()
end

function DialogManager:showSyncFrequencySettings()
    local dialog
    dialog = MultiInputDialog:new({
        title = _("Periodic Sync Frequency"),
        fields = {
            {
                text = self.settings:getSyncFrequency(),
                description = _("Minutes between synchronization"),
                input_type = "number"
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Apply"),
                    callback = function()
                        local fields = dialog:getFields()

                        self.settings:setSyncFrequency(math.max(1, fields[1]))

                        UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))

                        UIManager:close(dialog)
                    end,
                },
            },
        },
    })

    UIManager:show(dialog)
end

function DialogManager:showSessionThresholdSettings()
    local dialog
    dialog = MultiInputDialog:new({
        title = _("Session Thresholds"),
        fields = {
            {
                text = self.settings:getSessionThresholdSeconds(),
                description = _("Minimum Session Seconds"),
                input_type = "number",
            },
            {
                text = self.settings:getSessionThresholdPages(),
                description = _("Minimum Session Pages"),
                input_type = "number",
            },
        },
        buttons = {
            {
            {
                text = _("Cancel"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("Apply"),
                callback = function()
                    local fields = dialog:getFields()

                    self.settings:setSessionThresholdSeconds(math.max(0, fields[1]))
                    self.settings:setSessionThresholdPages(math.max(0, fields[2]))

                    UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))

                    UIManager:close(dialog)
                end,
            },
            },
        },
    })

    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function DialogManager:showDownloadDirectorySettings()
    local dialog
    dialog = PathChooser:new({
        title = "Download Directory",
        select_file = false,
        show_files = false,
        path = self.settings:getDownloadDirectory(),
        onConfirm = function(newPath)
            self.settings:setDownloadDirectory(newPath)
        end,
    })

    UIManager:show(dialog)
end

function DialogManager:showUploadDirectorySettings()
    local current_directory = self.settings:getUploadDirectory()

    local dialog = PathChooser:new({
        title = _("Long-press folder's name to choose it"),
        select_directory = true,
        select_file = false,
        -- Only folders are listed so they are easy to spot and select even in
        -- directories that contain a lot of files.
        show_files = false,
        -- An empty string makes PathChooser fall back to the home folder,
        -- while nil would leave it in KOReader's own working directory.
        path = current_directory,
        onConfirm = function(newPath)
            if GrimmoryUpload.isDownloadDirectory(newPath, self.settings:getDownloadDirectory()) then
                -- Watching the download folder would send every book that
                -- was just downloaded straight back to Grimmory.
                self:toast(_("The upload folder cannot be inside the download folder"))
                return
            end

            self.settings:setUploadDirectory(newPath)

            UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))
        end,
    })

    UIManager:show(dialog)
end

function DialogManager:showUploadLibrarySettings()
    local dialog
    local ok, libraries = self.api:getLibraries()

    if not ok or type(libraries) ~= "table" then
        logger:err("Something went wrong loading libraries", libraries)
        self:toast(T(_("Could not load libraries: %1"), tostring(libraries)))
        return
    end

    local buttons = {
        {
            {
                text = _("Cancel Selection"),
                callback = function()
                    UIManager:close(dialog)
                end,
            }
        },
    }

    for _, library in ipairs(libraries) do
        for _, library_path in ipairs(library.paths or {}) do
            local text = library.name

            if #library.paths > 1 then
                text = library.name .. " (" .. tostring(library_path.path) .. ")"
            end

            table.insert(
                buttons,
                {
                    {
                        text = text,
                        callback = function()
                            logger:dbg("Set upload library to", library.id, library_path.id)

                            self.settings:setUploadLibrary({
                                id = library.id,
                                name = library.name,
                                path_id = library_path.id,
                                path = library_path.path,
                            })

                            UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))

                            UIManager:close(dialog)
                        end,
                    }
                }
            )
        end
    end

    if #buttons == 1 then
        self:toast(_("No libraries are available to upload into"))
        return
    end

    dialog = ButtonDialog:new({
        title = _("Upload Library"),
        buttons = buttons,
    })

    UIManager:show(dialog)
end

function DialogManager:showUploadShelfSettings()
    local dialog
    local ok, shelves = self.api:getShelves()

    if not ok or type(shelves) ~= "table" then
        logger:err("Something went wrong loading shelves", shelves)
        self:toast(T(_("Could not load shelves: %1"), tostring(shelves)))
        return
    end

    local buttons = {
        {
            {
                text = _("Cancel Selection"),
                callback = function()
                    UIManager:close(dialog)
                end,
            }
        },
        {
            {
                text = _("No Shelf"),
                callback = function()
                    self.settings:setUploadTargetShelf(nil)

                    UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))

                    UIManager:close(dialog)
                end,
            }
        },
    }

    for _, shelf in ipairs(shelves) do
        table.insert(
            buttons,
            {
                {
                    text = shelf.name,
                    callback = function()
                        logger:dbg("Set upload shelf to shelf ID", shelf.id)

                        self.settings:setUploadTargetShelf({ id = shelf.id, name = shelf.name })

                        UIManager:broadcastEvent(Event:new("GrimmorySettingsChanged"))

                        UIManager:close(dialog)
                    end,
                }
            }
        )
    end

    dialog = ButtonDialog:new({
        title = _("Upload Shelf"),
        buttons = buttons,
    })

    UIManager:show(dialog)
end

function DialogManager:showPluginUpdateCheck(skip_version_check)
    if not skip_version_check then
        -- Refresh the latest version on open.
        local close_message = self:toast(_("Checking for Updates"), 0)
        self.updater:fetchLatestVersion()
        pcall(close_message)
    end

    local dialog
    local latest_version = self.updater:getLatestReleaseVersion()
    local is_update_available = self.updater:isUpdateAvailable()

    local update_button_text = _("No update available")
    local title = _("Grimmory.koplugin is currently up-to-date.")

    if is_update_available then
        update_button_text = T(_("Update to %1"), latest_version)
        title = _("Update available for Grimmory.koplugin.")
    end

    dialog = ButtonDialog:new({
        title = title,
        buttons = {
            {
                {
                    text = update_button_text,
                    callback = function()
                        if is_update_available then
                            UIManager:close(dialog)

                            self:showPluginUpdater()
                        end
                    end,
                },
                {
                    text = _("Check for Updates"),
                    callback = function()
                        self.updater:fetchLatestVersion()
                        UIManager:close(dialog)
                        self:showPluginUpdateCheck(true)
                    end,
                },
            },
            {
                {
                    text = _("Close"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    })

    UIManager:show(dialog)
end

function DialogManager:showPluginUpdater()
    local dialog = ProgressbarDialog:new({
        title = _("Updating Grimmory Plugin"),
        progress_max = 100,
        refresh_time_seconds = 3,
        dismissable = false,
    })

    UIManager:show(dialog)

    UIManager:nextTick(function()
        self.updater:update(
            function(state, progress, message)
                dialog:reportProgress(progress)

                if state == "complete" then
                    UIManager:close(dialog)

                    UIManager:askForRestart(_("Grimmory plugin update will apply on next Restart."))
                elseif state == "failed" then
                    UIManager:close(dialog)

                    self:toast(T(_("Failed to update\n%1"), message), 0)
                end
            end
        )
    end)
end

function DialogManager:showProgressDialog(title, dismiss_callback, dismiss_text)
    local dialog
    local is_external_closing = false

    if dismiss_text == nil then
        dismiss_text = _("Terminate this task?")
    end

    dialog = ProgressbarDialog:new({
        title = _(title),
        progress_max = 100,
        refresh_time_seconds = 3,
        dismiss_text = dismiss_text,
        dismissable = dismiss_callback ~= nil,
        dismiss_callback = function ()
            if not is_external_closing then
                -- Only call the dismiss callback if we are closing
                -- from the progress bar dialog itself.
                pcall(dismiss_callback)
            end
        end
    })

    dialog:show()

    local close_callback = function()
        is_external_closing = true
        dialog:close()
    end

    local function update_callback(progress, total_progress)
        dialog.progress_max = total_progress
        dialog:reportProgress(progress)
    end

    return update_callback, close_callback
end

---@param progress ReadingSessionProgress
function DialogManager:showApplyProgressConfirmation(progress)
    -- TODO:

    -- Reading Progress is Available from Grimmory
    -- Go to page 25 from 25 minutes ago?

    local dialog = ConfirmBox:new({
        text = T(
            _("Go to latest location %1% from Grimmory?"),
            tostring(progress.end_progress)
        ),
        ok_callback = function()
            self.reading_progress_manager:applyProgress(progress)
        end,
    })

    UIManager:show(dialog)
end

return DialogManager