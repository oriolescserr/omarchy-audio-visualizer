# Audio Visualizer

An **Omarchy** bar widget that visualizes whatever you're listening to as a row of **spectrum bars**, with smooth movement and a subtle **fade in** / **fade out** when playback starts or stops.

[Cava](https://github.com/karlstav/cava) reads the **PipeWire** audio output, allowing the bars to react to the music in real time. The widget takes up **no space at all** when nothing is playing and automatically uses the bar's own **foreground colour**.

<img src="preview.png" alt="Audio Visualizer preview">

## Install

```bash
omarchy pkg add cava
omarchy plugin add https://github.com/oriolescserr/omarchy-audio-visualizer --enable
```

## Use

It works with anything that supports MPRIS: Spotify, browsers, mpv, VLC, and more.

| Action           | Result                                                                        |
| ---------------- | ----------------------------------------------------------------------------- |
| **Hover**        | Title over artist, in a bar-native tooltip. Long titles scroll like a ticker. |
| **Left click**   | A card with album art, album, progress and previous / play-pause / next       |
| **Middle click** | Pause                                                                         |

Album art is fetched once per track in the background, so it’s already available when the card opens. It only comes from safe places: public `https` links, your own files in `/tmp`, `$XDG_RUNTIME_DIR` and `~/Music`, and the cache folders of common music players. Anything else shows a placeholder.

<details>
<summary>Artwork rules in detail</summary>

Players that provide an `https` link, such as Spotify or web browsers, have their artwork downloaded with `curl` from public addresses only, without following redirects, limited to 4 MiB, 10 seconds, and JPEG, PNG, or WebP images up to 4096 px. Local artwork (`file://`) is only read from your own files in `/tmp`, from `$XDG_RUNTIME_DIR` (not from disks or shares mounted inside either), the music player folders in your cache (`~/.cache` or `$XDG_CACHE_HOME`: `media-art`, `vlc`, `rhythmbox`, `lollypop`, `quodlibet`, `cantata`, `strawberry`, `clementine`, `elisa`, `amberol`, `tauon`, `audacious`, `deadbeef`, `gapless`, `mpv`, `spotify`) and `~/Music`, also when these are symlinks to another disk. JPEGs with more than 64 scans are refused, since they take the decoder minutes. Anything else shows a placeholder.

</details>

### Extra artwork folders

To allow artwork from other folders, list them one per line (`~/` works) in `~/.config/oriolus.audio-visualizer/artwork-folders`. The file and its folder must be yours, writable only by you, and not symlinks; otherwise the list is ignored. `/`, your home folder and anything above it are refused. Wherever others can write to the folder a file is in, or to any folder above it up to the listed one, only your own files are shown. A player whose cache folder is not listed above can be added here.

### Keyboard

You can use the following keyboard shortcuts while the player is open:

| Key                  | Action                        |
| -------------------- | ----------------------------- |
| **Space** / **Enter** | Play / pause                  |
| **←** **→** (h l)    | Back / forward 5 seconds      |
| **↑** **↓** (k j)    | Player volume up / down       |
| **N** / **P**        | Next / previous track         |
| **0** - **9**          | Jump to 0 %–90 % of the track |
| **Esc**              | Close                         |

To open it without the mouse, bind a key in `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + ALT + M", "Audio Visualizer Card", "omarchy-shell oriolus.audio-visualizer toggle")
```

The same target also supports `open`, `close`, `playPause`, `next`, `previous`, `forward`, and `back` (10 seconds), so each of them can have its own key.

## Settings

The bar count is defined in the widget's entry in `~/.config/omarchy/shell.json`, an even number between **4** and **32** (odd values are rounded):

```bash
omarchy bar set oriolus.audio-visualizer bars 14
```

## Uninstall

```bash
omarchy plugin remove oriolus.audio-visualizer
```

Drop `cava` with `omarchy pkg drop cava` if nothing else is using it.
