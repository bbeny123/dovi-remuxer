# Dovi Remuxer

A native macOS app for working with Dolby Vision. Remux movies without re-encoding the video, extract individual streams, or build a hybrid with metadata from a donor.

[**Download for Apple silicon**](../../releases) · [Build from source](#build-from-source)

[![Hybrid workspace with a base video, a donor, and Dolby Vision metadata controls](.github/screenshots/hybrid.png)](.github/screenshots/hybrid.png)

## Features

**Hybrid** · Edit base metadata, transfer selected Dolby Vision levels, or inject a complete RPU.

- **Donor** aligns metadata from another source with the base video.
- **Generate** creates a new RPU from ProRes analysis.

<details>
<summary><strong>Remux</strong> · Batch remux to MKV or MP4 with track selection and optional Dolby Vision metadata fixes</summary>

[![Remux with audio and subtitle track selection for two files](.github/screenshots/remux.png)](.github/screenshots/remux.png)

</details>

<details>
<summary><strong>Export</strong> · Extract HEVC layers, Dolby Vision metadata (RPU), scene cuts, subtitles, MP3 audio, and PNG stills</summary>

[![Export with HEVC and metadata options and per-file track selection](.github/screenshots/export.png)](.github/screenshots/export.png)

</details>

<details>
<summary><strong>Info</strong> · Compare reports, view brightness plots and scene cuts, detect active-area offsets (L5), and run checks</summary>

**Report comparison**

[![Highlighted differences between the Dolby Vision and MediaInfo reports for two sources](.github/screenshots/report-diff.png)](.github/screenshots/report-diff.png)

**L5 active-area detection**

[![Four-corner L5 preview with boundary lines and five detected samples](.github/screenshots/l5.png)](.github/screenshots/l5.png)

</details>

<details>
<summary><strong>RPU Compare</strong> · Align and normalize RPUs, then compare metadata down to a single frame</summary>

[![RPU Compare showing source matches and highlighted metadata differences for one frame](.github/screenshots/rpu-compare.png)](.github/screenshots/rpu-compare.png)

</details>

<details>
<summary><strong>Subtitles</strong> · Compare, edit, and retime SRT files</summary>

[![Side-by-side subtitle comparison with highlighted edits and timestamps](.github/screenshots/subtitles.png)](.github/screenshots/subtitles.png)

</details>

<details>
<summary><strong>Watcher</strong> · Monitor a folder and sample incoming videos for Dolby Vision metadata</summary>

[![Watcher monitoring four files with CM 2.9, CM 4.0, and No RPU results](.github/screenshots/watcher.png)](.github/screenshots/watcher.png)

</details>

## Install

Requires **macOS 15 or later** and **Apple silicon** (`arm64`).

1. Download the app from [GitHub Releases](../../releases) and move it to Applications.

   <details>
   <summary>If macOS blocks the app</summary>

   For a download you trust, clear quarantine with this command.

   ```bash
   xattr -dr com.apple.quarantine "/Applications/Dovi Remuxer.app"
   ```

   </details>

2. Install the command-line tools with Homebrew.

   ```bash
   brew install ffmpeg mkvtoolnix dovi_tool media-info
   ```

3. In **Settings → Working files**, choose a working directory with room for large temporary files.

**Required tools** · [FFmpeg and ffprobe (9.1 or later)](https://ffmpeg.org/) · [MKVToolNix](https://mkvtoolnix.download/) · [dovi_tool](https://github.com/quietvoid/dovi_tool) · [MediaInfo](https://mediaarea.net/en/MediaInfo)

**Generate** uses Dolby’s [`cm_analyze`](https://professionalsupport.dolby.com/s/dolby-vision-professional-tools) for ProRes analysis. Full enhancement layer (FEL) reconstruction also requires [VapourSynth](https://www.vapoursynth.com/), [FFMS2](https://github.com/FFMS/ffms2), and [FELBaker](https://github.com/bbeny123/felbaker).

Tools installed via Homebrew are detected automatically. Set paths in **Settings → Tools** if needed.

## Build from source

Use Swift 6.2 or later on Apple silicon. Xcode Command Line Tools are sufficient. Run from the repository root.

```bash
bash Tools/build.sh --release
open ".build/Dovi Remuxer.app"
```

## License and credits

Released under the [MIT License](LICENSE).

Developed with AI assistance from OpenAI’s `gpt-6.1-sol` and `gpt-6.2-sol`.
