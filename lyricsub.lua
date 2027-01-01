-- LyricSub
-- This program is free software: you can redistribute it and/or modify
-- it under the terms of the GNU General Public License as published by
-- the Free Software Foundation.
local current_target_item = nil
local last_fetched_item = nil
local last_fetched_time = 0
local is_playing = false
local hidden_subtitle_path = nil
local handled_item_id = nil
local handled_playlist_id = nil
local target_playlist_id = nil
local lookup_deadline = 0
local network_retry_time = 0
local log_file_path = ""

local dialog = nil
local dialog_visible = false
local dialog_item_id = nil
local dialog_records = {}
local title_input, artist_input, result_list, status_label = nil, nil, nil, nil

local MENU_FIND_LYRICS = 1
local MENU_RELOAD_LYRICS = 2

-- Values of VLC 3's input_state_e, passed to playing_changed()
local INPUT_STATE_PLAYING = 2
local INPUT_STATE_END = 4

local LRCLIB_URL = "https://lrclib.net/"
local READ_SIZE_BYTES = 2048
-- VLC's window can freeze while a callback runs, so lookups must stay short
local MAX_LOOKUP_TIME_S = 6
local NETWORK_RETRY_DELAY_S = 60
local MAX_ACTIVATION_LOOKUPS = 3
local DUPLICATE_EVENT_TIME_S = 2
local DOWNLOAD_NAME = "lyricsub_download"
local DOWNLOAD_POLL_TIME_S = 0.02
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

local function parse_lrclib_record(json)
    return {
        title = json_string_field(json, "trackName") or "",
        artist = json_string_field(json, "artistName") or "",
        album = json_string_field(json, "albumName") or "",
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

local function get_match_score(record, duration_s)
    local type_penalty = record.synced and 0 or record.plain and 10 or 20
    if not record.duration_s or not duration_s then
        return type_penalty
    end
    return type_penalty + math.abs(record.duration_s - duration_s)
end

local function pick_search_result(json, title, artist, duration_s)
    local wanted_title = normalize(clean_title(title))
    local best, best_score = nil, nil
    for _, object in ipairs(split_json_objects(json)) do
        local record = parse_lrclib_record(object)
        local difference_s = record.duration_s and math.abs(record.duration_s - duration_s)
        if has_result(record) and difference_s and difference_s <= MAX_DURATION_DIFFERENCE_S and
            normalize(clean_title(record.title)) == wanted_title and share_artist_word(record.artist, artist) then
            local score = get_match_score(record, duration_s)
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

local function current_playlist_id()
    local success, id = pcall(function()
        return vlc.playlist.current()
    end)
    return success and id or nil
end

local function start_lookup(item_id)
    current_target_item = item_id
    target_playlist_id = current_playlist_id()
    lookup_deadline = os.time() + MAX_LOOKUP_TIME_S
end

local function mark_fetched(item_id)
    last_fetched_item = item_id
    last_fetched_time = os.time()
end

-- VLC keeps vlc.input.item() unchanged during a callback, but the playlist moves on
local function has_track_changed()
    return get_item_id(current_item()) ~= current_target_item or current_playlist_id() ~= target_playlist_id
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
        version = "1.2.0",
        author = "AkshuAgrwl",
        url = 'https://github.com/AkshuAgrwl/LyricSub',
        description = "A VLC Media Player extension that automatically fetches and injects synchronized lyrics via LRCLIB as subtitles.",
        shortdesc = "LyricSub",
        capabilities = {"menu", "input-listener", "meta-listener", "playing-listener"}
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
    -- VLC sends no events until activate() returns, so check for skipped tracks here
    for _ = 1, MAX_ACTIVATION_LOOKUPS do
        playing_changed()
        if not is_playing or not has_track_changed() then
            break
        end
    end
    return true
end

function close()
    if dialog then
        dialog:hide()
    end
    dialog_visible = false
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

local function get_variable(get_object, name)
    local success, value = pcall(function()
        return vlc.var.get(get_object(), name)
    end)
    return success and value or nil
end

-- Without a visualization or video, VLC blocks for seconds on every selected subtitle line,
-- which freezes skipping, stopping and quitting
local function can_show_subtitles()
    local success, vout = pcall(function()
        return vlc.object.vout()
    end)
    if success and vout then
        return true
    end
    local visualization = get_variable(vlc.object.aout, "audio-visual")
    if visualization and visualization ~= "" and visualization ~= "none" then
        return true
    end
    local video_track = get_variable(vlc.object.input, "video-es")
    return type(video_track) == "number" and video_track >= 0
end

function inject_file(path)
    if vlc.input and vlc.input.add_subtitle then
        local is_visible = can_show_subtitles()
        local success, err = pcall(function()
            vlc.input.add_subtitle(path, is_visible)
        end)
        if success then
            hidden_subtitle_path = not is_visible and path or nil
            if not is_visible then
                log_msg("WARN", "No visualization or video to show lyrics on. Subtitle added but not selected.")
            end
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
        return true
    end
    log_msg("ERROR", "Could not write temp subtitle file to: " .. path)
    return false
end

local function get_srt_path(key)
    return get_temp_dir() .. get_path_separator() .. "lyricsub_" .. generate_hash(key) .. ".srt"
end

local function get_cache_path(item_id, title, artist, duration_s)
    if title == "" or artist == "" then
        return get_srt_path("item|" .. item_id)
    end
    local key = artist .. "|" .. title
    if duration_s then
        key = key .. "|" .. math.floor(duration_s + 0.5)
    end
    return get_srt_path(key)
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

local function has_node(message, name)
    if message.name == name then
        return true
    end
    for _, child in ipairs(message.children or {}) do
        if has_node(child, name) then
            return true
        end
    end
    return false
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local data = f:read("*a")
    f:close()
    return data
end

local function wait_briefly()
    local end_time = os.clock() + DOWNLOAD_POLL_TIME_S
    while os.clock() < end_time do
    end
end

-- vlc.stream() cannot time out, and VLC deadlocks if a callback blocks for 10 seconds.
-- VLM downloads in the background, so a stuck request can be cancelled.
local function request_lrclib(path)
    if vlc.keep_alive then
        vlc.keep_alive()
    end
    local url = LRCLIB_URL .. path
    local download_path = get_temp_dir() .. get_path_separator() .. DOWNLOAD_NAME .. ".tmp"
    os.remove(download_path)

    log_msg("DEBUG", "Request URL: " .. url)
    local vlm = vlc.vlm()
    vlm:execute_command("del " .. DOWNLOAD_NAME)
    vlm:execute_command("new " .. DOWNLOAD_NAME .. " broadcast enabled")
    local setup = "setup " .. DOWNLOAD_NAME
    vlm:execute_command(setup .. ' input "' .. url .. '"')
    vlm:execute_command(setup .. " option demux=dump")
    vlm:execute_command(setup .. " option no-interact")
    vlm:execute_command(setup .. ' option demuxdump-file="' .. download_path:gsub("\\", "/") .. '"')
    vlm:execute_command("control " .. DOWNLOAD_NAME .. " play")

    local err_code = nil
    while has_node(vlm:execute_command("show " .. DOWNLOAD_NAME), "instance") do
        if has_track_changed() then
            log_msg("WARN", "Track changed during download. Aborting lookup.")
            err_code = "aborted"
            break
        elseif os.time() >= lookup_deadline then
            log_msg("WARN", "Lookup is taking too long. Aborting.")
            err_code = "unavailable"
            break
        end
        wait_briefly()
    end
    vlm:execute_command("del " .. DOWNLOAD_NAME)

    local data = read_file(download_path)
    os.remove(download_path)
    if err_code then
        return err_code, nil
    elseif not data or data == "" then
        return "unavailable", nil
    end
    return nil, data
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

    -- VLC hides the HTTP status, so a 404 looks like a connection failure
    if not is_reachable then
        err_code = request_lrclib("")
        if err_code then
            return err_code == "aborted" and "aborted" or "network", nil
        end
    end
    return "not_found", nil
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

local function set_status(text)
    status_label:set_text(text)
    dialog:update()
end

local function fill_dialog(status)
    dialog_item_id = get_item_id(current_item())
    dialog_records = {}
    title_input:set_text(clean_title(get_title()))
    artist_input:set_text(clean_artist(get_artist()))
    result_list:clear()
    set_status(status)
end

local function refill_if_song_changed()
    if get_item_id(current_item()) == dialog_item_id then
        return false
    end
    fill_dialog("The song changed. Search again for this one.")
    return true
end

local function describe_record(record)
    local parts = {record.artist .. " - " .. record.title}
    if record.album ~= "" then
        table.insert(parts, record.album)
    end
    if record.duration_s then
        table.insert(parts, string.format("%d:%02d", math.floor(record.duration_s / 60),
            math.floor(record.duration_s % 60)))
    end
    table.insert(parts, record.synced and "synced" or "not synced")
    return table.concat(parts, " | ")
end

local function search_records(title, artist)
    local path = "api/search?track_name=" .. url_encode(title)
    if artist ~= "" then
        path = path .. "&artist_name=" .. url_encode(artist)
    end
    local err_code, data = request_lrclib(path)
    if err_code then
        return err_code, nil
    end
    local records = {}
    for _, object in ipairs(split_json_objects(data)) do
        local record = parse_lrclib_record(object)
        if record.synced or record.plain then
            table.insert(records, record)
        end
    end
    return nil, records
end

local function on_search_click()
    if refill_if_song_changed() then
        return
    end
    local title = trim(title_input:get_text())
    if title == "" then
        set_status("Enter a title to search.")
        return
    end

    dialog_records = {}
    result_list:clear()
    set_status("Searching...")
    start_lookup(dialog_item_id)
    local success, err_code, records = pcall(search_records, title, trim(artist_input:get_text()))
    if not success then
        log_msg("ERROR", "Exception during manual search: " .. tostring(err_code))
        set_status("Search failed. See the log for details.")
        return
    elseif err_code == "aborted" then
        refill_if_song_changed()
        return
    elseif err_code then
        log_msg("ERROR", "Manual search could not reach LRCLIB.")
        set_status("Could not reach LRCLIB. Try again later.")
        return
    end

    local item = current_item()
    local duration_s = item and get_duration_s(item)
    table.sort(records, function(a, b)
        return get_match_score(a, duration_s) < get_match_score(b, duration_s)
    end)
    dialog_records = records
    for i, record in ipairs(records) do
        result_list:add_value(describe_record(record), i)
    end
    if #records == 0 then
        set_status("No lyrics found. Try a shorter title or an empty artist.")
    else
        set_status(#records .. " found, best match first. Select one and click Use this.")
    end
end

local function on_use_click()
    if refill_if_song_changed() then
        return
    end
    local item = current_item()
    if not item then
        set_status("Play a song first.")
        return
    end
    local record = dialog_records[next(result_list:get_selection())]
    if not record then
        set_status("Select a result first.")
        return
    end

    local duration_s = get_duration_s(item)
    local srt_content = build_lyrics_srt(record.synced, record.plain, duration_s)
    if srt_content == "" then
        set_status("This result has no usable lyrics.")
        return
    end
    log_msg("INFO", "Manually selected: " .. describe_record(record))
    local cache_path = get_cache_path(dialog_item_id, get_title(), get_artist(), duration_s)
    if write_and_inject_srt(cache_path, srt_content) then
        mark_fetched(dialog_item_id)
        set_status("Lyrics applied and remembered for this song.")
    else
        set_status("Could not save the lyrics. See the log for details.")
    end
end

local function show_dialog()
    if not dialog then
        dialog = vlc.dialog("LyricSub - Find lyrics")
        -- Position arguments: column, row, column span, row span
        dialog:add_label("Title:", 1, 1, 1, 1)
        title_input = dialog:add_text_input("", 2, 1, 3, 1)
        dialog:add_label("Artist:", 1, 2, 1, 1)
        artist_input = dialog:add_text_input("", 2, 2, 3, 1)
        dialog:add_button("Search", on_search_click, 4, 3, 1, 1)
        result_list = dialog:add_list(1, 4, 4, 1)
        status_label = dialog:add_label("", 1, 5, 4, 1)
        dialog:add_button("Use this", on_use_click, 3, 6, 1, 1)
        dialog:add_button("Close", close, 4, 6, 1, 1)
    end
    dialog:show()
    dialog_visible = true
    fill_dialog(current_item() and "Edit the title or artist if needed, then search." or "Play a song first.")
end

function menu()
    return {
        [MENU_FIND_LYRICS] = "Find lyrics manually...",
        [MENU_RELOAD_LYRICS] = "Reload lyrics"
    }
end

function trigger_menu(id)
    if id == MENU_FIND_LYRICS then
        show_dialog()
    elseif id == MENU_RELOAD_LYRICS then
        log_msg("INFO", "Reloading lyrics.")
        last_fetched_item = nil
        update_lyrics(true)
    end
end

function input_changed()
    collectgarbage()
    handled_item_id = nil
    if is_playing then
        update_lyrics()
    end
    return true
end

-- After a skip, VLC can report the new track as playing before it switches vlc.input.item()
local function is_previous_track()
    return get_item_id(current_item()) == handled_item_id and current_playlist_id() ~= handled_playlist_id
end

function playing_changed(input_state)
    if input_state then
        is_playing = input_state == INPUT_STATE_PLAYING
        -- VLC reports each track change twice; only a later end means the song is being replayed
        if input_state == INPUT_STATE_END and os.time() - last_fetched_time > DUPLICATE_EVENT_TIME_S then
            last_fetched_item = nil
        end
    elseif vlc.playlist then
        local s, status = pcall(function()
            return vlc.playlist.status()
        end)
        is_playing = s and status == "playing"
    end

    if is_playing and not is_previous_track() then
        update_lyrics()
        if dialog_visible then
            refill_if_song_changed()
        end
    end
    return true
end

function status_changed()
    return playing_changed()
end

function meta_changed()
end

function update_lyrics(skip_cache)
    local item = current_item()
    if not item then
        return false
    end

    local item_id = get_item_id(item)
    start_lookup(item_id)
    handled_item_id, handled_playlist_id = item_id, target_playlist_id
    if item_id == last_fetched_item then
        if hidden_subtitle_path and can_show_subtitles() then
            inject_file(hidden_subtitle_path)
        end
        return true
    end

    local duration_s = get_duration_s(item)
    if inject_local_lrc(item_id, duration_s) then
        mark_fetched(item_id)
        return true
    end

    local title = get_title()
    local artist = get_artist()
    local cache_path = get_cache_path(item_id, title, artist, duration_s)
    if not skip_cache and file_exists(cache_path) then
        log_msg("INFO", "Found cached lyrics for " .. artist .. " - " .. title .. ". Bypassing LRCLIB.")
        inject_file(cache_path)
        mark_fetched(item_id)
        return true
    end

    if title == "" or artist == "" then
        log_msg("WARN", "Missing metadata. Cannot fetch lyrics.")
        return false
    end

    if not skip_cache and os.time() < network_retry_time then
        log_msg("WARN", "LRCLIB was unreachable a moment ago. Skipping lookup.")
        show_message("error_network", "Network connection error")
        mark_fetched(item_id)
        return false
    end

    log_msg("INFO", "Fetching lyrics for: " .. artist .. " - " .. title)
    local err_code, record = fetch_lrclib(title, artist, duration_s)
    if err_code == "aborted" then
        return false
    end
    if has_track_changed() then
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
        network_retry_time = os.time() + NETWORK_RETRY_DELAY_S
        show_message("error_network", "Network connection error")
    else
        log_msg("INFO", "Lyrics not found on LRCLIB.")
        show_message("error_notfound", "Lyrics not found")
    end

    mark_fetched(item_id)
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
