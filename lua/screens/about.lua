-- About screen: firmware version + credits for third-party assets.
--
-- The version lines are built at runtime from ez.system.get_firmware_info()
-- so they always match the running build. The credits are firmware-
-- embedded markdown (lua/docs/about.md, read via ez.docs.read), so the
-- screen works without a LittleFS upload.

local ui = require("ezui")

local About = { title = "About" }

local DOC_PATH = "@about.md"

-- "ezOS v1.2.3 (abc1234)" plus the build date, from the running firmware.
local function version_md()
    local info = ez.system.get_firmware_info and ez.system.get_firmware_info() or {}
    local ver = info.version and info.version ~= "" and ("v" .. tostring(info.version):gsub("^v", "")) or "dev build"
    local sha = info.build_sha and tostring(info.build_sha):sub(1, 7) or nil
    -- Test builds already carry "+test.<sha7>" in the version string.
    if sha == "" or (sha and ver:find(sha, 1, true)) then sha = nil end
    local line = "**ezOS " .. ver .. (sha and (" (" .. sha .. ")") or "") .. "**"
    if info.build_at and info.build_at ~= "" then
        line = line .. "\n\nBuilt " .. tostring(info.build_at)
    end
    return line .. "\n\n"
end

local function page_md()
    local credits = ez.docs and ez.docs.read and ez.docs.read(DOC_PATH) or ""
    return version_md() .. credits
end

function About.initial_state()
    return { md = page_md() }
end

function About:build(state)
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("About", { back = true }),
        ui.scroll({ grow = 1 },
            ui.padding({ 4, 10, 8, 10 }, ui.markdown(state.md or page_md()))
        ),
        ui.hint_bar({ { "ud", "scroll" }, { "Alt+M", "my QR" }, { "back", "back" } }),
    })
end

function About:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

function About.menu()
    return {{ title = "Show my QR", on_press = function()
        require("screens.chat.contact_qr").open()
    end }}
end

return About
