# LyricSub

A lightweight background extension for VLC Media Player that automatically fetches synchronized lyrics from LRCLIB and injects them as subtitles in real time.

Uses **LRCLIB (https://lrclib.net/)**, a free and open source database for plain and synchronized song lyrics.

## Installation

1. Download the `lyricsub.lua` file from this repository.
2. Place it into your VLC extensions directory:
   - **Windows (All Users):** `C:\Program Files\VideoLAN\VLC\lua\extensions\`
   - **Windows (Current User):** `%APPDATA%\vlc\lua\extensions\`
   - **Linux:** `~/.local/share/vlc/lua/extensions/` or `/usr/share/vlc/lua/extensions/`
   - **macOS:** `/Applications/VLC.app/Contents/MacOS/share/lua/extensions/`
3. Restart VLC Media Player.

## Usage

1. In the header, open **View** dropdown.
2. Enable **LyricSub**.

and you're ready to jam!

### Note:

Due to the limitations of VLC, subtitles are not visible with audio files. A workaround for this is to enable Visualizations for audio files.

1. In the header, go to **Audio** -> **Visualizations**.
2. Choose any visualization (eg. `Spectrometer`).

Without a visualization, LyricSub adds the lyrics but leaves them unselected, because VLC stalls when it has nowhere to draw them. If you turn one on mid-song, pause and resume to show the lyrics. If you turn it off mid-song, disable the subtitle track too.

The extension supports Intelligent Matching, i.e., it can use the embedded ID3 tags in audio file (like an `.mp3` or `.flac`) to fetch the artist and title. If the file lacks metadata or tag, it fallbacks to filename search. The format of filename should follow:

#### `<Artist> - <Title>.<ext>` (Example: `Linkin Park - Numb.mp3`)

## Fixing wrong or missing lyrics

Once enabled, **View** -> **LyricSub** has two options:

- **Find lyrics manually...** opens a window where you can edit the title and artist, search LRCLIB and pick a result with **Use this**. Your choice is remembered in the cache for that song. A local `.lrc` file still takes priority the next time it plays.
- **Reload lyrics** looks the current song up again, replacing the cached lyrics (including a manual choice) if new ones are found.

To turn the extension off, use **Deactivate** in the same menu.

## How lyrics are found

1. A local `.lrc` file (UTF-8) next to the song with the same name, such as `Numb.lrc` for `Numb.mp3`. This works offline and lets you use your own or corrected lyrics.
2. Previously downloaded lyrics from the cache.
3. LRCLIB, using the artist, title and duration. If there is no exact match, it searches by title and only accepts a result with the same title, a similar artist and a duration within 3 seconds. As a last resort it looks up the artist and title without the duration, so timing may be off if your file is a different version.

Tags like `[Explicit]`, `(2012 Remaster)` and `feat. ...` are ignored when there is no exact match. Instrumental tracks show "Instrumental".

## Files

- **Cache:** `lyricsub_*.srt` in your temp folder (`%TEMP%` on Windows, `/tmp` on Linux and macOS). Delete these to download lyrics again.
- **Log:** `lyricsub_debug.log` in the VLC config folder (`%APPDATA%\vlc` on Windows). It is reset each time the extension is enabled.
