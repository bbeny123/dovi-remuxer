# Dovi Remuxer

A native macOS app for Dolby Vision. Create CM v4.0 hybrids and edit, generate, or compare RPUs. Remux to MKV or MP4 without re-encoding the video, or export individual streams.

[**Download for Apple silicon**](../../releases) · [Build from source](#build-from-source)

[![Hybrid workspace with a base video, a donor, and Dolby Vision metadata controls](.github/screenshots/hybrid.png)](.github/screenshots/hybrid.png)

## Features

<details>
<summary><strong>Hybrid</strong> · Edit Dolby Vision metadata, transfer selected levels, or replace the entire RPU</summary>

**Donor** automatically aligns metadata from another source with the base video.

**Generate** creates a new RPU from ProRes analysis, with optional FEL reconstruction.

[![Generate with ProRes encoding, mastering display, and scene cut settings](.github/screenshots/generate.png)](.github/screenshots/generate.png)

</details>

<details>
<summary><strong>Remux</strong> · Batch remux to MKV or MP4 with automatic track selection, RPU fixes, and optional P7 → P8.1 conversion</summary>

[![Remux with audio and subtitle track selection for two files](.github/screenshots/remux.png)](.github/screenshots/remux.png)

</details>

<details>
<summary><strong>Export</strong> · Extract HEVC layers, RPUs, scene cuts, subtitles, MP3 audio, and PNG stills</summary>

[![Export with HEVC and metadata options and per-file track selection](.github/screenshots/export.png)](.github/screenshots/export.png)

</details>

<details>
<summary><strong>Info</strong> · Compare reports, view brightness plots and scene cuts, detect active-area offsets (L5), and check files for common issues</summary>

**Report comparison**

[![Highlighted differences between the Dolby Vision and MediaInfo reports for two sources](.github/screenshots/report-diff.png)](.github/screenshots/report-diff.png)

**L5 active-area detection**

[![Four-corner L5 preview with boundary lines and five detected samples](.github/screenshots/l5.png)](.github/screenshots/l5.png)

**Check**

[![Check results for Dolby Vision metadata, audio tracks, and subtitles](.github/screenshots/check.png)](.github/screenshots/check.png)

</details>

<details>
<summary><strong>RPU Compare</strong> · Align and normalize RPUs, then compare them as a whole, frame by frame, or by metadata level</summary>

[![RPU Compare highlighting frame-by-frame differences in Level 1 metadata](.github/screenshots/rpu-compare.png)](.github/screenshots/rpu-compare.png)

</details>

<details>
<summary><strong>Subtitles</strong> · Compare, edit, and synchronize SRT files with highlighted text and timing differences</summary>

[![Side-by-side subtitle comparison with highlighted edits and timestamps](.github/screenshots/subtitles.png)](.github/screenshots/subtitles.png)

</details>

<details>
<summary><strong>Watcher</strong> · Monitor a folder and sample incoming videos for Dolby Vision metadata</summary>

[![Watcher showing CM 2.9, CM 4.0, No DV, and No RPU results](.github/screenshots/watcher.png)](.github/screenshots/watcher.png)

</details>

<details>
<summary><strong>Queue</strong> · Manage and reorder jobs, track progress and remaining time, and reuse completed processing stages</summary>

[![Queue with a completed export, an active Hybrid job, and four waiting remuxes](.github/screenshots/queue.png)](.github/screenshots/queue.png)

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

3. In **Settings → Working files**, choose a working directory with plenty of free space.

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

Developed with AI assistance from `gpt-6.1-sol`, `gpt-6.2-sol`, `gpt-6.3-astra`, and `claude-opus-5-6`.
