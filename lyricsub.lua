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

local LRCLIB_URL = "https://lrclib.net/"
local READ_SIZE_BYTES = 2048
local MAX_DURATION_DIFFERENCE_S = 3
local DEFAULT_DURATION_S = 240
local MAX_LINE_DURATION_S = 15
local LAST_LINE_DURATION_S = 10

local IGNORED_ARTIST_WORDS = {
    the = true,
    ["and"] = true,
    of = true,
    feat = true,
    ft = true,
    featuring = true
}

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

local function find_closing_quote(json, open_quote)
    local pos = json:find('["\\]', open_quote + 1)
    while pos and json:sub(pos, pos) == "\\" do
        pos = json:find('["\\]', pos + 2)
    end
    return pos
end

local function json_string_field(json, key)
    local _, open_quote = json:find('"' .. key .. '"%s*:%s*"')
    local close_quote = open_quote and find_closing_quote(json, open_quote)
    if not close_quote or close_quote == open_quote + 1 then
        return nil
    end
    return (json:sub(open_quote + 1, close_quote - 1):gsub("\\(.)", JSON_ESCAPES))
end

local function split_json_objects(json)
    local objects = {}
    local object_start = nil
    local pos = json:find('["{}]')
    while pos do
        local char = json:sub(pos, pos)
        if char == '"' then
            pos = find_closing_quote(json, pos)
            if not pos then
                break
            end
        elseif char == "{" then
            object_start = pos
        elseif object_start then
            table.insert(objects, json:sub(object_start, pos))
            object_start = nil
        end
        pos = json:find('["{}]', pos + 1)
    end
    return objects
end

local function is_complete_json(data)
    local structure = data:gsub("\\.", ""):gsub('"[^"]*"', ""):gsub('".*$', "")
    local _, opened = structure:gsub("[{%[]", "")
    local _, closed = structure:gsub("[}%]]", "")
    return opened > 0 and opened == closed
end

local function parse_lrclib_record(json)
    return {
        title = json_string_field(json, "trackName") or "",
        artist = json_string_field(json, "artistName") or "",
        duration_s = tonumber(json:match('"duration"%s*:%s*([%d%.]+)')),
        instrumental = json:find('"instrumental"%s*:%s*true') ~= nil,
        synced = json_string_field(json, "syncedLyrics"),
        plain = json_string_field(json, "plainLyrics")
    }
end

local function has_result(record)
    return record.synced or record.plain or record.instrumental
end

local function is_noise_tag(text)
    text = text:lower()
    return text:find("^explicit") or text:find("remaster", 1, true) or text:find("^feat[%.%s]") or
               text:find("^ft[%.%s]") or text:find("^featuring%s")
end

local function strip_from(text, pattern)
    local start = text:lower():find(pattern)
    return start and text:sub(1, start - 1) or text
end

local function strip_featured(text)
    return strip_from(strip_from(strip_from(text, "%s+feat%.%s"), "%s+ft%.%s"), "%s+featuring%s")
end

local function clean_title(title)
    local function drop_noise(group)
        if is_noise_tag(trim(group:sub(2, -2))) then
            return ""
        end
    end
    local cleaned = title:gsub("%b()", drop_noise):gsub("%b[]", drop_noise)
    cleaned = strip_from(strip_featured(cleaned), "%s+%-%s+[^%-]*remaster[^%-]*$")
    cleaned = trim((cleaned:gsub("%s+", " ")))
    return cleaned ~= "" and cleaned or title
end

local function clean_artist(artist)
    local cleaned = trim(strip_featured(artist:match("^[^;]*")))
    return cleaned ~= "" and cleaned or artist
end

local function normalize(text)
    return (text:lower():gsub("[%s%p]+", ""))
end

local function share_artist_word(artist_a, artist_b)
    local words = {}
    for word in artist_a:lower():gmatch("[^%s%p]+") do
        words[word] = not IGNORED_ARTIST_WORDS[word]
    end
    for word in artist_b:lower():gmatch("[^%s%p]+") do
        if words[word] then
            return true
        end
    end
    return normalize(artist_a) == normalize(artist_b)
end

local function pick_search_result(json, title, artist, duration_s)
    local wanted_title = normalize(clean_title(title))
    local best, best_score = nil, nil
    for _, object in ipairs(split_json_objects(json)) do
        local record = parse_lrclib_record(object)
        local difference_s = record.duration_s and math.abs(record.duration_s - duration_s)
        if has_result(record) and difference_s and difference_s <= MAX_DURATION_DIFFERENCE_S and
            normalize(clean_title(record.title)) == wanted_title and share_artist_word(record.artist, artist) then
            local type_penalty = record.synced and 0 or record.plain and 10 or 20
            local score = type_penalty + difference_s
            if not best or score < best_score then
                best, best_score = record, score
            end
        end
    end
    return best
end

local function parse_lrc(text)
    local offset_s = (tonumber(text:match("%[offset:%s*%+?(%-?%d+)%s*%]")) or 0) / 1000
    local lines = {}
    for line in (text .. "\n"):gmatch("(.-)\r?\n") do
        local times = {}
        local rest = line
        while true do
            local minutes, seconds, remaining = rest:match("^%s*%[(%d+):(%d+%.?%d*)%](.*)$")
            if not minutes then
                break
            end
            table.insert(times, tonumber(minutes) * 60 + tonumber(seconds))
            rest = remaining
        end
        local lyric = trim((rest:gsub("<%d+:%d+%.?%d*>", "")))
        for _, time in ipairs(times) do
            table.insert(lines, {
                time = math.max(0, time - offset_s),
                text = lyric,
                order = #lines
            })
        end
    end
    table.sort(lines, function(a, b)
        if a.time == b.time then
            return a.order < b.order
        end
        return a.time < b.time
    end)

    local merged = {}
    for _, line in ipairs(lines) do
        local previous = merged[#merged]
        if previous and previous.time == line.time then
            previous.text = trim(previous.text .. "\r\n" .. line.text)
        else
            table.insert(merged, line)
        end
    end
    return merged
end

local function current_item()
    if not vlc.input then
        return nil
    end
    local success, item = pcall(function()
        return vlc.input.item()
    end)
    return success and item or nil
end

local function get_duration_s(item)
    local success, duration_s = pcall(function()
        return item:duration()
    end)
    if success and type(duration_s) == "number" and duration_s > 0 then
        return duration_s
    end
    return nil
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

local function build_synced_srt(lines)
    local cues = {}
    for i, line in ipairs(lines) do
        local next_line = lines[i + 1]
        local end_time = next_line and math.min(next_line.time, line.time + MAX_LINE_DURATION_S) or
                             (line.time + LAST_LINE_DURATION_S)
        if line.text ~= "" then
            table.insert(cues, tostring(i) .. "\r\n" .. seconds_to_srt_time(line.time) .. " --> " ..
                seconds_to_srt_time(end_time) .. "\r\n" .. line.text .. "\r\n\r\n")
        end
    end
    return table.concat(cues)
end

local function build_single_cue_srt(start_s, end_s, text)
    -- A blank line would end the SRT cue and hide the remaining verses
    local clean_text = string.gsub(trim(text), "%s*\n%s*", "\r\n")
    return "1\r\n" .. seconds_to_srt_time(start_s) .. " --> " .. seconds_to_srt_time(end_s) .. "\r\n" ..
               clean_text .. "\r\n\r\n"
end

local function build_lyrics_srt(synced_lyrics, plain_lyrics, duration_s)
    local srt_content = synced_lyrics and build_synced_srt(parse_lrc(synced_lyrics)) or ""
    if srt_content == "" and plain_lyrics and trim(plain_lyrics) ~= "" then
        srt_content = build_single_cue_srt(0, duration_s or DEFAULT_DURATION_S, plain_lyrics)
    end
    return srt_content
end

local function write_and_inject_srt(path, srt_content)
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

local function get_srt_path(key)
    return get_temp_dir() .. get_path_separator() .. "lyricsub_" .. generate_hash(key) .. ".srt"
end

local function show_message(key, text)
    local path = get_srt_path(key)
    if file_exists(path) then
        inject_file(path)
    else
        write_and_inject_srt(path, build_single_cue_srt(2, 8, text))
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

local function request_lrclib(path)
    if get_item_id(current_item()) ~= current_target_item then
        log_msg("WARN", "Track changed before request. Aborting lookup.")
        return "aborted", nil
    end
    if vlc.keep_alive then
        vlc.keep_alive()
    end

    local url = LRCLIB_URL .. path
    log_msg("DEBUG", "Request URL: " .. url)
    local s = vlc.stream(url)
    if not s then
        return "unavailable", nil
    end

    local chunks = {}
    while true do
        if get_item_id(current_item()) ~= current_target_item then
            log_msg("WARN", "Track changed during download. Aborting stream read.")
            return "aborted", nil
        end

        local chunk = s:read(READ_SIZE_BYTES)
        if not chunk or chunk == "" then
            break
        end
        table.insert(chunks, chunk)

        -- Keep-Alive connections may not signal the end of the response
        if chunk:find("[}%]]%s*$") and is_complete_json(table.concat(chunks)) then
            break
        end
    end
    return nil, table.concat(chunks)
end

local function get_lrclib_record(title, artist, duration_s)
    local path = "api/get?track_name=" .. url_encode(title) .. "&artist_name=" .. url_encode(artist)
    if duration_s then
        path = path .. "&duration=" .. math.floor(duration_s + 0.5)
    end
    local err_code, data = request_lrclib(path)
    if err_code then
        return err_code, nil
    end
    local record = parse_lrclib_record(data)
    if not has_result(record) then
        return "not_found", nil
    end
    return nil, record
end

local function find_lrclib_record(title, artist, duration_s)
    local err_code, record = get_lrclib_record(title, artist, duration_s)
    if record or err_code == "aborted" then
        return err_code, record
    end
    local is_reachable = err_code == "not_found"

    if duration_s then
        local data
        err_code, data = request_lrclib("api/search?track_name=" .. url_encode(clean_title(title)))
        if err_code == "aborted" then
            return err_code, nil
        elseif data then
            is_reachable = true
            record = pick_search_result(data, title, artist, duration_s)
            if record then
                log_msg("INFO", "Matched by search: " .. record.artist .. " - " .. record.title)
                return nil, record
            end
        elseif not is_reachable then
            return "network", nil
        end
    end

    local short_title, short_artist = clean_title(title), clean_artist(artist)
    if duration_s or short_title ~= title or short_artist ~= artist then
        err_code, record = get_lrclib_record(short_title, short_artist, nil)
        if record or err_code == "aborted" then
            return err_code, record
        end
        is_reachable = is_reachable or err_code == "not_found"
    end

    -- vlc.stream() hides the HTTP status, so a 404 looks like a connection failure
    if is_reachable or vlc.stream(LRCLIB_URL) then
        return "not_found", nil
    end
    return "network", nil
end

local function fetch_lrclib(title, artist, duration_s)
    local success, err_code, record = pcall(find_lrclib_record, title, artist, duration_s)
    if not success then
        log_msg("ERROR", "Exception during LRCLIB fetch: " .. tostring(err_code))
        return "error", nil
    end
    return err_code, record
end

local function read_local_lrc(item_id)
    if not item_id:find("^file:") then
        return nil
    end
    local lrc_uri, replaced = item_id:gsub("%.[^%./]+$", ".lrc")
    if replaced == 0 then
        return nil
    end
    local success, data = pcall(function()
        local s = vlc.stream(lrc_uri)
        if not s then
            return nil
        end
        local chunks = {}
        local chunk = s:read(READ_SIZE_BYTES)
        while chunk and chunk ~= "" do
            table.insert(chunks, chunk)
            chunk = s:read(READ_SIZE_BYTES)
        end
        return table.concat(chunks)
    end)
    if not success then
        log_msg("ERROR", "Could not read local lyrics: " .. tostring(data))
        return nil
    end
    return data and (data:gsub("^\239\187\191", ""))
end

local function inject_local_lrc(item_id, duration_s)
    local lrc = read_local_lrc(item_id)
    if not lrc then
        return false
    end
    local plain_lyrics = ("\n" .. lrc):gsub("\n%s*%[%a+:[^\n]*", "\n")
    local srt_content = build_lyrics_srt(lrc, plain_lyrics, duration_s)
    if srt_content == "" then
        log_msg("WARN", "Local .lrc file has no lyrics. Trying LRCLIB.")
        return false
    end
    log_msg("INFO", "Using local .lrc file.")
    write_and_inject_srt(get_srt_path("local|" .. item_id), srt_content)
    return true
end

function input_changed()
    collectgarbage()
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
    local item = current_item()
    if not item then
        return false
    end

    local item_id = get_item_id(item)
    current_target_item = item_id
    if item_id == last_fetched_item then
        return true
    end

    local duration_s = get_duration_s(item)
    if inject_local_lrc(item_id, duration_s) then
        last_fetched_item = item_id
        return true
    end

    local title = get_title()
    local artist = get_artist()
    if title == "" or artist == "" then
        log_msg("WARN", "Missing metadata. Cannot fetch or cache.")
        return false
    end

    local cache_key = artist .. "|" .. title
    if duration_s then
        cache_key = cache_key .. "|" .. math.floor(duration_s + 0.5)
    end
    local cache_path = get_srt_path(cache_key)
    if file_exists(cache_path) then
        log_msg("INFO", "Found cached lyrics for " .. artist .. " - " .. title .. ". Bypassing LRCLIB.")
        inject_file(cache_path)
        last_fetched_item = item_id
        return true
    end

    log_msg("INFO", "Fetching lyrics for: " .. artist .. " - " .. title)
    local err_code, record = fetch_lrclib(title, artist, duration_s)
    if err_code == "aborted" then
        return false
    end
    if get_item_id(current_item()) ~= item_id then
        log_msg("ERROR", "Injection aborted to prevent crash: Track changed during network download.")
        return false
    end

    local srt_content = record and build_lyrics_srt(record.synced, record.plain, duration_s) or ""
    if srt_content ~= "" then
        log_msg("INFO", "Lyrics found successfully. Saving to local cache.")
        write_and_inject_srt(cache_path, srt_content)
    elseif record and record.instrumental then
        log_msg("INFO", "Track is instrumental.")
        show_message("instrumental", "Instrumental")
    elseif err_code == "network" or err_code == "error" then
        log_msg("ERROR", "Could not reach LRCLIB.")
        show_message("error_network", "Network connection error")
    else
        log_msg("INFO", "Lyrics not found on LRCLIB.")
        show_message("error_notfound", "Lyrics not found")
    end

    last_fetched_item = item_id
    return true
end

function get_title()
    local item = current_item()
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
    local item = current_item()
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
