-- LyricSub
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU General Public License as published by
-- the Free Software Foundation.
local current_target_item = nil
local last_fetched_item = nil
local is_playing = false
local log_file_path = ""

-- Values of VLC 3's input_state_e, passed to playing_changed()
local INPUT_STATE_PLAYING = 2
local INPUT_STATE_END = 4

local JSON_ESCAPES = {
    ['"'] = '"',
    ["\\"] = "\\",
    ["/"] = "/",
    n = "\n",
    r = "",
    t = " ",
    b = "",
    f = "",
    u = "\\u"
}

local function json_string_field(json, key)
    local _, open_quote = json:find('"' .. key .. '"%s*:%s*"')
    if not open_quote then
        return nil
    end
    local pos = json:find('["\\]', open_quote + 1)
    while pos and json:sub(pos, pos) == "\\" do
        pos = json:find('["\\]', pos + 2)
    end
    if not pos or pos == open_quote + 1 then
        return nil
    end
    return (json:sub(open_quote + 1, pos - 1):gsub("\\(.)", JSON_ESCAPES))
end

local function is_complete_json(data)
    local structure = data:gsub("\\.", ""):gsub('"[^"]*"', ""):gsub('".*$', "")
    local _, open_braces = structure:gsub("{", "")
    local _, close_braces = structure:gsub("}", "")
    return open_braces > 0 and open_braces == close_braces
end

local function split_artist_title(name)
    local filename = name:gsub("^(.+)%.%w+$", "%1")
    local artist, title = filename:match("^(.-)%s+%-%s+(.+)$")
    if not artist then
        artist, title = filename:match("^(.-)%-(.*)$")
    end
    if not artist then
        return "", filename
    end
    return trim(artist), trim(title)
end

function descriptor()
    return {
        title = "LyricSub",
        version = "1.1.0",
        author = "AkshuAgrwl",
        url = 'https://github.com/AkshuAgrwl/LyricSub',
        description = "A VLC Media Player extension that automatically fetches and injects synchronized lyrics via LRCLIB as subtitles.",
        shortdesc = "LyricSub",
        capabilities = {"input-listener", "meta-listener", "playing-listener"}
    }
end

function init_logger()
    local config_dir = ""
    if vlc.config and vlc.config.configdir then
        local s, dir = pcall(vlc.config.configdir)
        if s and dir then
            config_dir = dir
        end
    end

    local platform = get_platform()

    if config_dir == "" then
        if platform == "windows" then
            config_dir = os.getenv("APPDATA") .. "\\vlc"
        else
            config_dir = os.getenv("HOME") .. "/.config/vlc"
        end
    end

    if platform == "windows" then
        log_file_path = config_dir .. "\\lyricsub_debug.log"
    else
        log_file_path = config_dir .. "/lyricsub_debug.log"
    end

    local f = io.open(log_file_path, "w")
    if f then
        local time_str = os.date("%Y-%m-%d %H:%M:%S")
        f:write(string.format("[%s] [INFO] === LyricSub Activated ===\n", time_str))
        f:write(string.format("[%s] [INFO] Platform: %s | Version: %s\n", time_str, platform, descriptor().version))
        f:write(string.format("[%s] [INFO] Log location: %s\n", time_str, log_file_path))
        f:close()
    end
end

function log_msg(level, message)
    if not log_file_path or log_file_path == "" then
        return
    end
    local f = io.open(log_file_path, "a")
    if f then
        local time_str = os.date("%Y-%m-%d %H:%M:%S")
        f:write(string.format("[%s] [%s] %s\n", time_str, tostring(level), tostring(message)))
        f:close()
    end
end

function get_item_id(item)
    if not item then
        return ""
    end
    local s, uri = pcall(function()
        return item:uri()
    end)
    if s and uri then
        return uri
    end
    return tostring(item)
end

function activate()
    init_logger()
    if vlc.input then
        local s, i = pcall(function()
            return vlc.input.item()
        end)
        if s and i then
            current_target_item = get_item_id(i)
        end
    end
    playing_changed()
    return true
end

function close()
    vlc.deactivate()
end

function deactivate()
    log_msg("INFO", "=== LyricSub Deactivated ===")
    return true
end

function seconds_to_srt_time(seconds)
    local h = math.floor(seconds / 3600)
    local m = math.floor((seconds % 3600) / 60)
    local s = math.floor(seconds % 60)
    local ms = math.floor((seconds - math.floor(seconds)) * 1000)
    return string.format("%02d:%02d:%02d,%03d", h, m, s, ms)
end

function get_temp_dir()
    local platform = get_platform()
    return (platform == "unix") and "/tmp" or (os.getenv("TEMP") or os.getenv("TMP") or "C:\\Temp")
end

function get_path_separator()
    return get_platform() == "unix" and "/" or "\\"
end

function generate_hash(str)
    if not str then
        return "00000000"
    end
    local hash = 5381
    for i = 1, #str do
        hash = (hash * 33 + string.byte(str, i)) % 4294967296
    end
    return string.format("%08x", math.floor(hash))
end

function file_exists(path)
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

function inject_file(path)
    if vlc.input and vlc.input.add_subtitle then
        local success, err = pcall(function()
            vlc.input.add_subtitle(path, true)
        end)
        if success then
            log_msg("INFO", "Injected subtitle successfully at: " .. path)
        else
            log_msg("ERROR", "Failed to inject subtitle: " .. tostring(err))
        end
    end
end

function create_and_inject_srt(path, plain_lyrics, synced_lyrics, fallback_msg)
    local item = nil
    if vlc.input then
        local s, i = pcall(function()
            return vlc.input.item()
        end)
        if s then
            item = i
        end
    end
    if not item and vlc.item then
        item = vlc.item
    end

    local duration = 240
    if item then
        local s_dur, d = pcall(function()
            return item:duration()
        end)
        if s_dur and type(d) == "number" and d > 0 then
            duration = d
        end
    end

    local srt_content = ""

    if fallback_msg then
        local display_text = (type(fallback_msg) == "string") and fallback_msg or "Lyrics not found"
        srt_content = "1\r\n"
        srt_content = srt_content .. seconds_to_srt_time(2) .. " --> " .. seconds_to_srt_time(8) .. "\r\n"
        srt_content = srt_content .. display_text .. "\r\n\r\n"
    else
        if synced_lyrics and synced_lyrics ~= "" then
            local lines = {}
            for line in string.gmatch(synced_lyrics .. "\n", "(.-)\n") do
                line = string.gsub(line, "\r", "")
                local m, sec, text = string.match(line, "%[(%d+)%:(%d+%.?%d*)%]%s*(.*)")
                if m and sec then
                    local time_in_sec = tonumber(m) * 60 + tonumber(sec)
                    table.insert(lines, {
                        time = time_in_sec,
                        text = trim(text)
                    })
                end
            end

            if #lines > 0 then
                for i, l in ipairs(lines) do
                    local start_time = l.time
                    local end_time = (i < #lines) and lines[i + 1].time or (start_time + 10)
                    if end_time - start_time > 15 then
                        end_time = start_time + 15
                    end

                    if l.text ~= "" then
                        srt_content = srt_content .. tostring(i) .. "\r\n"
                        srt_content = srt_content .. seconds_to_srt_time(start_time) .. " --> " ..
                                          seconds_to_srt_time(end_time) .. "\r\n"
                        srt_content = srt_content .. l.text .. "\r\n\r\n"
                    end
                end
            end
        end

        if srt_content == "" then
            if not plain_lyrics or plain_lyrics == "" then
                log_msg("ERROR", "No usable lyrics in LRCLIB response.")
                return
            end
            -- A blank line would end the SRT cue and hide the remaining verses
            local clean_text = string.gsub(trim(plain_lyrics), "%s*\n%s*", "\r\n")
            srt_content = "1\r\n"
            srt_content = srt_content .. seconds_to_srt_time(0) .. " --> " .. seconds_to_srt_time(duration) .. "\r\n"
            srt_content = srt_content .. clean_text .. "\r\n\r\n"
        end
    end

    local f = io.open(path, "wb")
    if f then
        f:write("\239\187\191")
        f:write(srt_content)
        f:close()
        inject_file(path)
    else
        log_msg("ERROR", "Could not write temp subtitle file to: " .. path)
    end
end

function url_encode(str)
    if not str then
        return ""
    end
    str = string.gsub(str, "\n", "\r\n")
    str = string.gsub(str, "([^%w %-%_%.%~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return string.gsub(str, " ", "%%20")
end

function fetch_lrclib(title_x, artist_x)
    local status, err_code, plain, synced = pcall(function()
        local url = "https://lrclib.net/api/get?track_name=" .. url_encode(title_x) .. "&artist_name=" ..
                        url_encode(artist_x)
        log_msg("DEBUG", "Request URL: " .. url)

        local s = vlc.stream(url)
        if not s then
            -- vlc.stream() hides the HTTP status, so a 404 looks like a connection failure
            if vlc.stream("https://lrclib.net/") then
                log_msg("DEBUG", "LRCLIB is reachable but returned no result.")
                return "not_found", nil, nil
            end
            log_msg("ERROR", "Failed to open network stream.")
            return "network", nil, nil
        end

        log_msg("DEBUG", "Stream connection established. Reading payload...")

        local data = ""
        while true do
            local curr_item = nil
            if vlc.input then
                local success, i = pcall(function()
                    return vlc.input.item()
                end)
                if success and i then
                    curr_item = get_item_id(i)
                end
            end
            if curr_item ~= current_target_item then
                log_msg("WARN", "Track changed during download. Aborting stream read.")
                return "aborted", nil, nil
            end

            local chunk = s:read(2048)
            if not chunk or chunk == "" then
                break
            end
            data = data .. chunk

            if is_complete_json(data) then
                log_msg("DEBUG", "Full JSON payload detected. Breaking Keep-Alive block.")
                break
            end
        end

        if data == "" or data:find("404 Not Found") or data:find('"statusCode":%s*404') then
            log_msg("DEBUG", "API returned 404 or empty data.")
            return "not_found", nil, nil
        end

        local syn = json_string_field(data, "syncedLyrics")
        local pln = json_string_field(data, "plainLyrics")

        return nil, pln, syn
    end)

    if not status then
        log_msg("ERROR", "Exception during LRCLIB fetch: " .. tostring(err_code))
        return "error", nil, nil
    end
    return err_code, plain, synced
end

function input_changed()
    collectgarbage()
    if vlc.input then
        local s, i = pcall(function()
            return vlc.input.item()
        end)
        if s and i then
            current_target_item = get_item_id(i)
        end
    end
    if is_playing then
        update_lyrics()
    end
    return true
end

function playing_changed(input_state)
    if input_state then
        is_playing = input_state == INPUT_STATE_PLAYING
        if input_state == INPUT_STATE_END then
            last_fetched_item = nil
        end
    elseif vlc.playlist then
        local s, status = pcall(function()
            return vlc.playlist.status()
        end)
        is_playing = s and status == "playing"
    end

    if is_playing then
        update_lyrics()
    end
    return true
end

function status_changed()
    return playing_changed()
end

function meta_changed()
end

function update_lyrics()
    local item = nil
    if vlc.input then
        local s, i = pcall(function()
            return vlc.input.item()
        end)
        if s and i then
            item = i
        end
    end
    if not item then
        return false
    end

    local start_item_str = get_item_id(item)

    current_target_item = start_item_str

    if start_item_str == last_fetched_item then
        return true
    end

    local songtitle = get_title()
    local songartist = get_artist()

    if not songtitle or songtitle == "" or not songartist or songartist == "" then
        log_msg("WARN", "Missing metadata. Cannot fetch or cache.")
        return false
    end

    local temp_dir = get_temp_dir()
    local sep = get_path_separator()
    local cache_key = generate_hash(songartist .. "|" .. songtitle)
    local cache_path = temp_dir .. sep .. "lyricsub_" .. cache_key .. ".srt"

    if file_exists(cache_path) then
        log_msg("INFO", "Found cached lyrics for " .. songartist .. " - " .. songtitle .. " (" .. cache_key ..
            "). Bypassing LRCLIB.")
        inject_file(cache_path)
        last_fetched_item = start_item_str
        return true
    end

    log_msg("INFO", "Fetching lyrics for: " .. songartist .. " - " .. songtitle)

    local err_code, plain_lrc, synced_lrc = fetch_lrclib(songtitle, songartist)

    if err_code == "aborted" then
        return false
    end

    local post_item = nil
    if vlc.input then
        local s, i = pcall(function()
            return vlc.input.item()
        end)
        if s and i then
            post_item = i
        end
    end

    if get_item_id(post_item) ~= start_item_str then
        log_msg("ERROR", "Injection aborted to prevent crash: Track changed during network download.")
        return false
    end

    if err_code == "network" or err_code == "error" then
        log_msg("ERROR", "Network error. Reusing static error subtitle.")
        local net_err_key = generate_hash("error_network")
        local err_path = temp_dir .. sep .. "lyricsub_" .. net_err_key .. ".srt"
        if file_exists(err_path) then
            inject_file(err_path)
        else
            create_and_inject_srt(err_path, nil, nil, "Network connection error")
        end
    elseif err_code == "not_found" or not (plain_lrc or synced_lrc) then
        log_msg("INFO", "Lyrics not found on LRCLIB. Reusing static not-found subtitle.")
        local nf_err_key = generate_hash("error_notfound")
        local err_path = temp_dir .. sep .. "lyricsub_" .. nf_err_key .. ".srt"
        if file_exists(err_path) then
            inject_file(err_path)
        else
            create_and_inject_srt(err_path, nil, nil, "Lyrics not found")
        end
    else
        log_msg("INFO", "Lyrics found successfully. Saving to local cache (" .. cache_key .. ").")
        create_and_inject_srt(cache_path, plain_lrc, synced_lrc, false)
    end

    last_fetched_item = start_item_str
    return true
end

function get_title()
    local item = vlc.item or vlc.input.item()
    if item then
        local metas = item:metas()
        if metas["title"] and metas["title"] ~= "" then
            return metas["title"]
        end
        local name = item:name()
        if name then
            local _, title = split_artist_title(name)
            return title
        end
    end
    return ""
end

function get_artist()
    local item = vlc.item or vlc.input.item()
    if item then
        local metas = item:metas()
        if metas["artist"] and metas["artist"] ~= "" then
            return metas["artist"]
        end
        local name = item:name()
        if name then
            return (split_artist_title(name))
        end
    end
    return ""
end

function trim(str)
    if not str then
        return ""
    end
    return (string.gsub(str, "^%s*(.-)%s*$", "%1"))
end

function is_window_path(path)
    return string.match(path, "^(%a:\\).+$")
end

function get_platform()
    if is_window_path(vlc.config.datadir()) then
        return "windows"
    else
        return "unix"
    end
end
