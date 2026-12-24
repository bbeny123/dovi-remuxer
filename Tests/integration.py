"""Real tools and isolated media fixtures kept on the specified external volume."""
import argparse
import json
import os
import pathlib
import shlex
import shutil
import signal
import struct
import subprocess
import tempfile
from threading import Timer
from xml.etree import ElementTree

parser = argparse.ArgumentParser()
parser.add_argument("binary", type=pathlib.Path)
parser.add_argument("--temp-root", type=pathlib.Path, required=True)
parser.add_argument("--sample", type=pathlib.Path, required=True, help="Unmodified DV7 MKV sample")
args = parser.parse_args()
release_file = pathlib.Path(__file__).resolve().parents[1] / "Sources/DoviRemuxerCore/Resources/Release.txt"
app_writer = f"dovi_remuxer v{int(release_file.read_text())}"
root = pathlib.Path(tempfile.mkdtemp(prefix="dovi-remuxer-checks-", dir=args.temp_root))


def run(command, success=True, *, env=None):
    result = subprocess.run([str(x) for x in command], capture_output=True, timeout=90, env=env)
    if (result.returncode == 0) != success:
        raise AssertionError(f"exit {result.returncode}: {command}\n{result.stdout.decode(errors='replace')}\n{result.stderr.decode(errors='replace')}")
    return result


def probe(path):
    return json.loads(run(["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", path]).stdout)


def writing_application(path):
    tracks = json.loads(run(["mediainfo", "--Output=JSON", path]).stdout)["media"]["track"]
    return next(track["Encoded_Application"] for track in tracks if track["@type"] == "General")


def cli(path, *options, success=True):
    return run([args.binary, "remux", path, "--config", config, *options], success)


def video_hash(path):
    return run(["ffmpeg", "-v", "error", "-i", path, "-map", "0:v:0", "-c:v", "copy", "-f", "hash", "-hash", "sha256", "-"]).stdout


def signal_mp4_dv7_layers(path, output, base_track_id, el_entry=b"dvhe", video_edit_ms=None, video_delay_ms=0):
    """Mark the generated EL entry and add its standard dependency on BL.

    The moov atom comes after mdat, so sample offsets stay valid.
    """
    def atom(name, body):
        return struct.pack(">I4s", 8 + len(body), name) + body

    movie_scale = None

    def rewrite(data, edit_video=False):
        nonlocal movie_scale
        result = bytearray()
        while data:
            size, name = struct.unpack_from(">I4s", data)
            assert 8 <= size <= len(data)
            body, data = data[8:size], data[size:]
            if name in {b"moov", b"trak", b"edts", b"mdia", b"minf", b"stbl"}:
                edit_children = (video_edit_ms is not None or video_delay_ms) and b"hvcC" in body if name == b"trak" else edit_video
                body = rewrite(body, edit_children)
                if name == b"trak" and el_entry in body and b"dvcC" in body:
                    body += atom(b"tref", atom(b"vdep", struct.pack(">I", base_track_id)))
            elif name == b"mvhd":
                assert body[0] == 0
                movie_scale = struct.unpack_from(">I", body, 12)[0]
            elif name == b"elst" and edit_video:
                assert struct.unpack_from(">II", body) == (0, 1)  # FFmpeg's version 0, single video edit.
                duration, media_time, rate = struct.unpack_from(">IiI", body, 8)
                if video_edit_ms is not None:
                    duration = round(video_edit_ms * movie_scale / 1000)
                if video_delay_ms:
                    delay = round(video_delay_ms * movie_scale / 1000)
                    body = struct.pack(">IIIiI", 0, 2, delay, -1, rate)
                else:
                    body = body[:8]
                body += struct.pack(">IiI", duration, media_time, rate)
            elif name == b"stsd":
                body = body[:8] + rewrite(body[8:])
            elif name == b"hev1":
                name, body = el_entry, body[:78] + rewrite(body[78:])
            elif name == b"dvcC":
                # This track contains EL and RPU. Clear bl_present_flag.
                body = body[:3] + bytes([body[3] & 0xFE]) + body[4:]
            result += atom(name, body)
        return bytes(result)

    output.write_bytes(rewrite(path.read_bytes()))


def interrupt_mux(command):
    process = subprocess.Popen([str(x) for x in command], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    timer = Timer(30, process.kill); timer.start()
    try:
        for line in process.stderr:
            if b"Starting " in line:
                process.send_signal(signal.SIGINT); break
        _, stderr = process.communicate(timeout=15)
        assert process.returncode == 130, (process.returncode, stderr)
    finally:
        timer.cancel()
        if process.poll() is None: process.kill(); process.communicate()


try:
    config = root / "config.json"
    settings = {
        "create_subfolder": False,
        "skip_commentary": {"audio": False},
        "temp_directories": [str(root / "temp")],
        "storage": {"app_data_directories": [str(root / "app-data")]},
        "remux": {"audio_languages": ["pl"], "srt_languages": ["pl"]},
    }
    config.write_text(json.dumps(settings))
    en = root / "eng.srt"; pl = root / "pol.srt"
    en.write_text("1\n00:00:00,000 --> 00:00:01,000\nEnglish\n")
    pl.write_text("1\n00:00:00,000 --> 00:00:01,000\nPolski\n")
    ass = root / "pol.ass"
    ass.write_text("[Script Info]\nScriptType: v4.00+\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\nStyle: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,ASS\n")
    attachment = root / "attachment.txt"; attachment.write_text("attachment payload")
    cover = root / "cover.png"
    run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:size=16x16", "-frames:v", "1", cover])
    base = root / "base.mkv"
    run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=5", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "2", "-map", "0:v", "-map", "1:a", "-map", "1:a", "-c:v", "libx264", "-g", "5", "-c:a", "ac3", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=pol", "-metadata:s:a:0", "title=Original English", "-metadata:s:a:1", "title=Original Polish", "-disposition:a:0", "comment+hearing_impaired+visual_impaired", "-disposition:a:1", "default", base])
    source = root / "Example.Film.2024.1080p.mkv"
    run(["mkvmerge", "-o", source, base, "--language", "0:eng", en, "--language", "0:pol", pl, "--language", "0:pol", ass,
         "--attachment-mime-type", "text/plain", "--attach-file", attachment, "--attachment-mime-type", "image/png", "--attach-file", cover])
    chapters = root / "chapters.xml"
    chapters.write_text('<?xml version="1.0" encoding="UTF-8"?><Chapters><EditionEntry><ChapterAtom><ChapterTimeStart>00:00:00.000000000</ChapterTimeStart><ChapterDisplay><ChapterString>Touché</ChapterString><ChapterLanguage>eng</ChapterLanguage></ChapterDisplay></ChapterAtom></EditionEntry></Chapters>', encoding="utf-8")
    unicode_source = root / "Unicode.2024.mkv"
    run(["mkvmerge", "-o", unicode_source, "--chapters", chapters, base])
    locale_env = {**os.environ, "LC_ALL": "C", "LANG": "C", "LC_CTYPE": "C"}
    locale_result = run([args.binary, "batch", unicode_source, "--config", config, "--output-dir", root / "unicode-out", "--preview"], env=locale_env)
    assert "Batch: 1 OK, 0 failed." in locale_result.stdout.decode()
    assert not (root / "unicode-out").exists()
    print("✓ Unicode chapter metadata works without an inherited UTF-8 locale (Finder launch)", flush=True)
    (root / "Example.Film.eng.srt").write_bytes(en.read_bytes())
    (root / "Example.Film.pol.forced.srt").write_bytes(pl.read_bytes())
    (root / "ExampleXFilm.eng.srt").write_bytes(en.read_bytes())
    (root / "Example.Film.pol.ass").write_bytes(ass.read_bytes())
    out = root / "out"
    preview = cli(source, "--output-dir", out, "--subfolder", "--preview")
    preview_commands = [shlex.split(line[4:]) for line in preview.stdout.decode().splitlines() if line.startswith("  $ ")]
    assert [pathlib.Path(command[0]).name for command in preview_commands] == ["mkvmerge"]
    assert not any(value.endswith(":und") for option, value in zip(preview_commands[0], preview_commands[0][1:]) if option == "--language")
    assert not out.exists() and not (root / "temp").exists()
    result = cli(source, "--output-dir", out, "--subfolder")
    executed_mux = [shlex.split(line.split("] $ ", 1)[1]) for line in result.stderr.decode().splitlines() if " / Mux / " in line and "] $ " in line]
    assert executed_mux == preview_commands[:1]
    job_logs = list((root / "temp").rglob("job.log"))
    assert len(job_logs) == 1 and all(line[4:] in job_logs[0].read_text() for line in preview.stdout.decode().splitlines() if line.startswith("  $ "))
    output = out / "Example Film" / "Example Film.mkv"
    info = probe(output)
    streams = info["streams"]
    assert [s["codec_name"] for s in streams if s["codec_type"] in ["video", "audio", "subtitle"]
            and not s["disposition"]["attached_pic"]] == ["h264", "ac3", "ac3", "subrip", "subrip", "subrip"]
    assert info["format"]["tags"]["title"] == "Example Film"
    mkvmerge_writer = run(["mkvmerge", "--version"]).stdout.decode().splitlines()[0]
    expected_mkv_writer = f"{app_writer} + {mkvmerge_writer}"
    assert writing_application(output) == expected_mkv_writer
    original_mux_metadata = json.loads(run(["mkvmerge", "-J", source]).stdout)["container"]["properties"]
    branded = json.loads(run(["mkvmerge", "-J", output]).stdout)
    assert {item["file_name"] for item in branded["attachments"]} == {"attachment.txt", "cover.png"}
    branded_metadata = branded["container"]["properties"]
    assert branded_metadata["muxing_application"] == original_mux_metadata["muxing_application"]
    assert (output.parent / "Example Film.pl.forced.srt").read_bytes() == pl.read_bytes()
    assert (output.parent / "Example Film.en.srt").read_bytes() == en.read_bytes()
    assert [s.get("tags", {}).get("language") for s in streams if s["codec_type"] == "audio"] == ["eng", "pol"]
    assert [s.get("tags", {}).get("title") for s in streams if s["codec_type"] == "audio"] == ["Original English", "AC-3 1.0"]
    assert video_hash(source) == video_hash(output)
    tagged = root / "Tagged.2024.mkv"
    tags_xml = root / "tags.xml"
    tags_xml.write_text("<Tags><Tag><Targets/><Simple><Name>TITLE</Name><String>Stale title</String></Simple>"
                        "<Simple><Name>ARTIST</Name><String>Keep this tag</String></Simple></Tag></Tags>")
    run(["mkvmerge", "-o", tagged, "--title", "Source title", "--global-tags", tags_xml, base, en])
    for label, title in [("retitled", "Chosen title"), ("cleared", "")]:
        directory = root / label
        cli(tagged, "--output-dir", directory, "--name", label, "--title", title, "--no-auto-subtitles")
        result = directory / (label + ".mkv")
        identification = json.loads(run(["mkvmerge", "-J", result]).stdout)
        assert identification["container"]["properties"].get("title", "") == title
        tags = probe(result)["format"]["tags"]
        assert "Stale title" not in tags.values() and tags["ARTIST"] == "Keep this tag"
        assert video_hash(tagged) == video_hash(result)
    track_uid = json.loads(run(["mkvmerge", "-J", tagged]).stdout)["tracks"][2]["properties"]["uid"]
    track_tags = root / "track-tags.xml"
    track_tags.write_text(f"<Tags><Tag><Targets><TrackUID>{track_uid}</TrackUID></Targets>"
                          "<Simple><Name>TITLE</Name><String>Stale track title</String></Simple>"
                          "<Simple><Name>TITLE</Name><TagLanguage>pol</TagLanguage><DefaultLanguage>0</DefaultLanguage>"
                          "<String>Polish title</String></Simple>"
                          "<Simple><Name>ARTIST</Name><String>Keep track credit</String></Simple></Tag></Tags>")
    run(["mkvpropedit", tagged, "--tags", f"track:3:{track_tags}"])
    track_tags.write_text("<Tags><Tag><Targets/><Simple><Name>TITLE</Name><String>Dialogue only</String></Simple></Tag></Tags>")
    run(["mkvpropedit", tagged, "--tags", f"track:4:{track_tags}"])
    cli(tagged, "--output-dir", root / "track-tags", "--name", "Track tags", "--audio", "2", "--subtitles", "3", "--no-auto-subtitles")
    track_output = root / "track-tags/Track tags.mkv"
    _, audio, subtitle = probe(track_output)["streams"]
    assert audio["tags"]["title"] == "AC-3 1.0"
    assert subtitle["tags"]["title"] == "Dialogue only"
    saved_tags = ElementTree.fromstring(run(["mkvextract", track_output, "tags", "-"]).stdout)
    assert not any(item.findtext("Name") == "TITLE" and item.findtext("DefaultLanguage") != "0"
                   for tag in saved_tags.findall("Tag") if tag.find("Targets/TrackUID") is not None for item in tag.findall("Simple"))
    assert any(tag.findtext("Targets/TrackUID") == str(track_uid) and
               {("TITLE", "Polish title"), ("ARTIST", "Keep track credit")} <=
               {(item.findtext("Name"), item.findtext("String")) for item in tag.findall("Simple")}
               for tag in saved_tags.findall("Tag"))
    before = output.stat().st_mtime_ns
    result = cli(source, "--output-dir", out, "--subfolder")
    assert output.stat().st_mtime_ns == before and "Reusing completed remux" in result.stderr.decode()
    assert " / Mux / mkvmerge] $ " not in result.stderr.decode()
    assert b"\x1b[" not in result.stderr
    (output.parent / "Example Film.en.srt").unlink()
    cli(source, "--output-dir", out, "--subfolder")
    assert output.stat().st_mtime_ns == before and (output.parent / "Example Film.en.srt").exists()
    output.unlink()
    cli(source, "--output-dir", out, "--subfolder")
    assert video_hash(source) == video_hash(output)
    print("✓ MKV selection, attachments, SRT discovery/copies, title, video copy and checkpoint reuse", flush=True)

    missing_config = root / "missing-editor.json"
    missing_config.write_text(json.dumps({**settings, "tools": {"mkvpropedit": "/missing/dovi-remuxer/mkvpropedit"}}))
    missing_output = root / "missing-editor"
    rejected = run([args.binary, "remux", base, "--config", missing_config, "--output-dir", missing_output], success=False)
    assert "Missing tool mkvpropedit" in rejected.stderr.decode() and not list(missing_output.glob("*.mkv"))

    # Execute the real edit, then fail: its changed timestamp must not cause another mux.
    real_editor = shutil.which("mkvpropedit")
    editor = root / "failing-editor"
    editor.write_text("#!/usr/bin/env python3\nimport subprocess, sys\nsubprocess.run(" + repr([real_editor]) + " + sys.argv[1:], check=True)\nsys.exit(2)\n")
    editor.chmod(0o755)
    recovery_config = root / "recovery.json"
    recovery_config.write_text(json.dumps({**settings, "tools": {"mkvpropedit": str(editor)}}))
    recovery_dir = root / "recovery"
    command = [args.binary, "remux", base, "--config", recovery_config, "--output-dir", recovery_dir, "--name", "Recovery"]
    run(command, success=False)
    partial, = recovery_dir.glob(".*.partial.mkv")
    partial_identity = partial.stat().st_ino
    assert not (recovery_dir / "Recovery.mkv").exists()
    recovery_state = next(p for p in (root / "app-data").rglob("state.json")
                          if pathlib.Path(json.loads(p.read_text()).get("muxed", {}).get("path", "")).resolve() == partial.resolve())
    # In-place recovery permits a changed timestamp, never a replaced file.
    preserved_partial = partial.with_suffix(".preserved")
    partial.rename(preserved_partial)
    shutil.copyfile(preserved_partial, partial)
    refused = run(command, success=False)
    assert "Valid mux stage output is missing" in refused.stderr.decode()
    assert " / Writing application / " not in refused.stderr.decode()
    partial.unlink(); preserved_partial.rename(partial)
    recovery_config.write_text(json.dumps({**settings, "tools": {"mkvpropedit": real_editor}}))
    recovered = run(command)
    final = recovery_dir / "Recovery.mkv"
    assert " / Mux / mkvmerge] $ " not in recovered.stderr.decode()
    assert final.stat().st_ino == partial_identity and not partial.exists()
    assert writing_application(final) == expected_mkv_writer and video_hash(final) == video_hash(base)
    # A rename may finish before the published checkpoint is saved. Recover only
    # that inode, never a replacement with an identical size and timestamp.
    state = json.loads(recovery_state.read_text())
    state.pop("published")
    recovery_state.write_text(json.dumps(state))
    preserved_final = final.with_suffix(".preserved")
    final.rename(preserved_final)
    shutil.copyfile(preserved_final, final)
    stamp = preserved_final.stat()
    os.utime(final, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    refused = run(command, success=False)
    assert "Valid mux stage output is missing" in refused.stderr.decode()
    assert final.exists() and preserved_final.exists()
    final.unlink(); preserved_final.rename(final)
    recovered = run(command)
    assert " / Mux / mkvmerge] $ " not in recovered.stderr.decode()
    assert final.stat().st_ino == partial_identity
    assert pathlib.Path(json.loads(recovery_state.read_text())["published"]["path"]).resolve() == final.resolve()
    # Cancel after a real edit and before checkpoint commit. Retrying preserves the mux.
    editor.write_text("#!/usr/bin/env python3\nimport subprocess, sys, time\nsubprocess.run(" + repr([real_editor]) + " + sys.argv[1:], check=True)\nprint('EDIT_COMPLETE', file=sys.stderr, flush=True)\ntime.sleep(30)\n")
    recovery_config.write_text(json.dumps({**settings, "tools": {"mkvpropedit": str(editor)}}))
    cancel_metadata_dir = root / "cancel-metadata"
    cancel_metadata_command = [args.binary, "remux", base, "--config", recovery_config, "--output-dir", cancel_metadata_dir, "--name", "CancelledMetadata"]
    process = subprocess.Popen([str(x) for x in cancel_metadata_command], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    timer = Timer(30, process.kill); timer.start()
    try:
        for line in process.stderr:
            if b"EDIT_COMPLETE" in line:
                process.send_signal(signal.SIGINT); break
        _, stderr = process.communicate(timeout=15)
        assert process.returncode == 130, (process.returncode, stderr)
    finally:
        timer.cancel()
        if process.poll() is None: process.kill(); process.communicate()
    cancelled_partial, = cancel_metadata_dir.glob(".*.partial.mkv")
    cancelled_identity = cancelled_partial.stat().st_ino
    assert not (cancel_metadata_dir / "CancelledMetadata.mkv").exists()
    recovery_config.write_text(json.dumps({**settings, "tools": {"mkvpropedit": real_editor}}))
    recovered = run(cancel_metadata_command)
    cancelled_final = cancel_metadata_dir / "CancelledMetadata.mkv"
    assert cancelled_final.stat().st_ino == cancelled_identity and writing_application(cancelled_final) == expected_mkv_writer
    assert " / Mux / mkvmerge] $ " not in recovered.stderr.decode()
    print("✓ Optional editor skips cleanly; edit failure and cancellation preserve and resume the completed mux", flush=True)

    ids = {s["tags"]["language"]: s["index"] for s in probe(source)["streams"] if s.get("codec_name") == "subrip"}
    mp4dir = root / "mp4"
    mp4_options = ["--output-dir", mp4dir, "--format", "mp4", "--audio", "2,1", "--subtitles", f'{ids["pol"]},{ids["eng"]}', "--no-auto-subtitles", "--no-attachments"]
    preview = cli(source, *mp4_options, "--preview")
    result = cli(source, *mp4_options)
    preview_commands = [shlex.split(line[4:]) for line in preview.stdout.decode().splitlines() if line.startswith("  $ ")]
    executed_mux = [shlex.split(line.split("] $ ", 1)[1]) for line in result.stderr.decode().splitlines() if " / Mux / " in line and "] $ " in line]
    assert len(preview_commands) == 1 and pathlib.Path(preview_commands[0][0]).name == "ffmpeg" and executed_mux == preview_commands
    mux_command = preview_commands[0]
    assert mux_command[mux_command.index("-strict") + 1] == "-2"
    assert "-stats" in mux_command and mux_command[mux_command.index("-loglevel") + 1] == "error"
    assert "+faststart" not in mux_command and "language=und" not in mux_command
    mp4 = mp4dir / "Example Film.mp4"
    info = probe(mp4)
    lavf = next(line for line in run(["ffmpeg", "-version"]).stdout.decode().splitlines() if line.startswith("libavformat ")).removeprefix("libavformat").split("/")[-1].replace(" ", "")
    assert info["format"]["tags"]["encoder"] == f"{app_writer} + Lavf{lavf}"
    media = [s for s in info["streams"] if s["codec_type"] in ["video", "audio", "subtitle"]]
    assert [s["codec_name"] for s in media] == ["h264", "ac3", "ac3", "mov_text", "mov_text"]
    assert [s["tags"]["language"] for s in media[1:]] == ["pol", "eng", "pol", "eng"]
    assert [(s["tags"]["name"], s["tags"]["handler_name"]) for s in media if s["codec_type"] == "audio"] == [
        ("AC-3 1.0", "AC-3 1.0"), ("Original English", "Original English"),
    ]
    english_audio = next(s for s in media if s["codec_type"] == "audio" and s["tags"]["language"] == "eng")
    assert all(english_audio["disposition"][flag] == 1 for flag in ["comment", "hearing_impaired", "visual_impaired"])
    assert english_audio["disposition"]["default"] == 0
    assert video_hash(source) == video_hash(mp4)
    for extension in ["mkv", "mp4"]:
        cli(source, "--format", extension, "--output-dir", root / "no-chapters", "--no-chapters", "--no-attachments", "--no-auto-subtitles")
        assert not json.loads(run(["ffprobe", "-v", "error", "-show_chapters", "-of", "json", root / "no-chapters" / f"Example Film.{extension}"]).stdout)["chapters"]
    print("✓ MP4, ordered audio/subtitles, mov_text and preserved commentary/accessibility flags", flush=True)
    delayed_video = root / "Delayed video.mkv"
    run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=size=64x48:rate=24:duration=4", "-c:v", "libx264", "-bf", "0", delayed_video])
    delayed_chapters = root / "Delayed chapters.mkv"
    chapters.write_text('<?xml version="1.0" encoding="UTF-8"?><Chapters><EditionEntry>' + "".join(
        f"<ChapterAtom><ChapterTimeStart>00:00:0{seconds}.000</ChapterTimeStart>"
        f"<ChapterDisplay><ChapterString>{title}</ChapterString></ChapterDisplay></ChapterAtom>"
        for seconds, title in [(2, "Start"), (4, "Middle"), (6, "End marker")]) + "</EditionEntry></Chapters>")
    run(["mkvmerge", "-o", delayed_chapters, "--chapters", chapters, "--sync", "0:2000", delayed_video])
    cli(delayed_chapters, "--format", "mp4", "--output-dir", root / "chapters-mp4", "--no-auto-subtitles")
    with_chapters = root / "chapters-mp4/Delayed chapters.mp4"
    chapter_output = json.loads(run(["ffprobe", "-v", "error", "-show_chapters", "-of", "json", with_chapters]).stdout)
    assert [(float(chapter["start_time"]), chapter["tags"]["title"]) for chapter in chapter_output["chapters"]] == [
        (0.0, "Start"), (2.0, "Middle"), (4.0, "End marker")]
    assert float(probe(with_chapters)["streams"][0]["start_time"]) == 0
    print("✓ MP4 chapters use the normalized video timeline and preserve the end marker", flush=True)
    cli(mp4, "--format", "mkv", "--output-dir", root / "from-mp4", "--no-auto-subtitles")
    assert (root / "from-mp4" / "Example Film.mkv").exists()
    aac = root / "AAC.mp4"
    run(["ffmpeg", "-v", "error", "-i", base, "-map", "0:v", "-map", "0:a:0", "-c:v", "copy", "-c:a", "aac", "-metadata:s:a:0", "title=Original AAC", aac])
    inspected = run([args.binary, "inspect", aac, "--config", config]).stdout.decode()
    assert "Original AAC" in inspected
    for extension, extra in [("ts", []), ("m2ts", ["-mpegts_m2ts_mode", "1"])]:
        transport = root / ("Transport.2024." + extension)
        run(["ffmpeg", "-v", "error", "-i", base, "-map", "0:v", "-map", "0:a", "-c", "copy", *extra, "-f", "mpegts", transport])
        cli(transport, "--output-dir", root / extension)
        assert [s["codec_name"] for s in probe(root / extension / "Transport.mkv")["streams"]] == ["h264", "ac3", "ac3"]
    print("✓ MP4, TS and 192-byte M2TS inputs", flush=True)

    conflict = root / "conflict"; conflict.mkdir()
    occupied = conflict / "Example Film.en.srt"; occupied.write_text("keep this user file")
    result = cli(source, "--output-dir", conflict, success=False)
    movie = conflict / "Example Film.mkv"
    assert str(occupied).encode() in result.stderr
    assert not movie.exists() and occupied.read_text() == "keep this user file"
    occupied.unlink()
    cli(source, "--output-dir", conflict)
    assert occupied.read_bytes() == en.read_bytes()
    before = movie.stat().st_mtime_ns
    cli(source, "--output-dir", conflict, "--title", "Changed", success=False)
    assert before == movie.stat().st_mtime_ns
    print("✓ SRT conflict detected before mux; existing outputs preserved", flush=True)

    dvout = root / "dv7"
    # Sample remux uses the same muxers and publishes a distinct, bounded output.
    cli(source, "--output-dir", root / "sample-mkv", "--sample-seconds", "1")
    sample_mkv = root / "sample-mkv/Example Film.sample.mkv"
    assert 0.8 <= float(probe(sample_mkv)["format"]["duration"]) <= 1.3
    cli(source, "--output-dir", root / "sample-mp4", "--sample-seconds", "1", "--format", "mp4", "--no-attachments")
    sample_mp4 = root / "sample-mp4/Example Film.sample.mp4"
    assert 0.8 <= float(probe(sample_mp4)["format"]["duration"]) <= 1.5
    packets = json.loads(run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_packets", "-show_entries", "packet=dts_time", "-of", "json", sample_mp4]).stdout)["packets"]
    assert len(packets) < 10 and max(float(packet["dts_time"]) for packet in packets) < 1.1

    inspected = run([args.binary, "inspect", args.sample, "--config", config])
    assert "DV 7" in inspected.stdout.decode()
    assert "DV sample" not in inspected.stderr.decode()
    remuxed = cli(args.sample, "--output-dir", dvout, "--name", "DV7", "--subtitles", "none", "--no-auto-subtitles")
    assert "DV sample" not in remuxed.stderr.decode()
    dv = dvout / "DV7.mkv"
    assert video_hash(args.sample) == video_hash(dv)
    assert any(s.get("dv_profile") == 7 for s in probe(dv)["streams"][0].get("side_data_list", []))
    cli(args.sample, "--output-dir", root / "blocked", "--format", "mp4", "--audio", "none", "--subtitles", "none", "--no-auto-subtitles", success=False)
    print("✓ DV7 without extra RPU sampling, video preservation and MP4 rejection", flush=True)

    raw = root / "replacement.hevc"
    run(["ffmpeg", "-v", "error", "-i", args.sample, "-map", "0:v:0", "-t", "0.5", "-c:v", "copy", "-f", "hevc", raw])
    bl, el = root / "bl.hevc", root / "el.hevc"
    run(["dovi_tool", "demux", "-i", raw, "--bl-out", bl, "--el-out", el])
    pair, dual_track = root / "pair.mkv", root / "Dual-track DV7.mp4"
    run(["mkvmerge", "--quiet", "-o", pair, "--default-duration", "0:24000/1001fps", f"={bl}",
         "--default-duration", "0:24000/1001fps", f"={el}"])
    unsigned = root / "Unpaired.mp4"
    run(["ffmpeg", "-v", "error", "-i", pair, "-itsoffset", "0.125", "-i", base,
         "-map", "0:v:1", "-map", "1:a:0", "-map", "0:v:0", "-c:v", "copy", "-c:a", "aac",
         "-strict", "-2", "-tag:v:0", "hev1", "-tag:v:1", "hvc1", unsigned])
    signal_mp4_dv7_layers(unsigned, dual_track, base_track_id=3)
    fallback = root / "Dual-track DV7 with hev1.mp4"
    signal_mp4_dv7_layers(unsigned, fallback, base_track_id=3, el_entry=b"hev1")
    for path, number_of_videos in [(unsigned, 2), (dual_track, 1), (fallback, 1)]:
        inspected = run([args.binary, "inspect", path, "--config", config]).stdout.decode()
        assert inspected.count("video #") == number_of_videos
    dual_out = root / "dual-track"
    reference = root / "dual-reference.bin"
    run(["dovi_tool", "extract-rpu", "-o", reference, el])
    for path in (dual_track, fallback):
        cli(path, "--format", "mp4", "--output-dir", dual_out, "--name", path.stem, "--no-auto-subtitles")
        joined = dual_out / (path.stem + ".mkv")
        video, audio = probe(joined)["streams"]
        assert any(item.get("dv_profile") == 7 and item.get("el_present_flag") == 1 for item in video["side_data_list"])
        original = probe(path)["streams"]
        expected_offset = float(original[1]["start_time"]) - float(original[2]["start_time"])
        assert abs(float(audio["start_time"]) - float(video["start_time"]) - expected_offset) < 0.002
        joined_hevc = joined.with_suffix(".hevc")
        result_rpu = joined.with_suffix(".bin")
        run(["ffmpeg", "-v", "error", "-i", joined, "-map", "0:v:0", "-c:v", "copy", "-f", "hevc", joined_hevc])
        run(["dovi_tool", "extract-rpu", "-o", result_rpu, joined_hevc])
        assert result_rpu.read_bytes() == reference.read_bytes()
    blocked = cli(dual_track, "--sample-seconds", "1", "--output-dir", dual_out, success=False)
    assert b"Sample is unavailable for dual-track Dolby Vision" in blocked.stderr
    trimmed, trimmed_pair = root / "Trimmed unpaired.mp4", root / "Trimmed dual-track DV7.mp4"
    run(["ffmpeg", "-v", "error", "-ss", "0.125", "-i", dual_track, "-map", "0", "-c", "copy",
         "-strict", "-2", "-tag:v:0", "hev1", "-tag:v:1", "hvc1", trimmed])
    signal_mp4_dv7_layers(trimmed, trimmed_pair, base_track_id=3)
    blocked = cli(trimmed_pair, "--output-dir", dual_out, "--name", "Trimmed", "--no-auto-subtitles", success=False)
    assert b"Base MP4 has hidden frames before the cut. Use the untrimmed source." in blocked.stderr
    assert b"-f framecrc" not in blocked.stderr and not (dual_out / "Trimmed.mkv").exists()
    tail_trimmed = root / "Tail-trimmed dual-track DV7.mp4"
    signal_mp4_dv7_layers(unsigned, tail_trimmed, base_track_id=3, video_edit_ms=225)
    assert float(probe(tail_trimmed)["streams"][2]["duration"]) < float(probe(dual_track)["streams"][2]["duration"])
    blocked = cli(tail_trimmed, "--output-dir", dual_out, "--name", "Tail-trimmed", "--no-auto-subtitles", success=False)
    assert b"Base MP4 has hidden frames after the cut. Use the untrimmed source." in blocked.stderr
    assert b"-f framecrc" not in blocked.stderr and not (dual_out / "Tail-trimmed.mkv").exists()
    delayed = root / "Delayed dual-track DV7.mp4"
    full_video = probe(dual_track)["streams"][2]
    signal_mp4_dv7_layers(unsigned, delayed, base_track_id=3, video_delay_ms=125)
    cli(delayed, "--output-dir", dual_out, "--name", "Delayed", "--no-auto-subtitles")
    delayed_mkv = probe(dual_out / "Delayed.mkv")["streams"]
    delayed_mp4 = probe(delayed)["streams"]
    assert abs(float(delayed_mkv[1]["start_time"]) - float(delayed_mkv[0]["start_time"])
               - (float(delayed_mp4[1]["start_time"]) - float(delayed_mp4[2]["start_time"]))) < 0.002
    delayed_trim = root / "Delayed and tail-trimmed dual-track DV7.mp4"
    signal_mp4_dv7_layers(unsigned, delayed_trim, base_track_id=3, video_delay_ms=125,
                         video_edit_ms=round(float(full_video["duration"]) * 1000) - 125)
    blocked = cli(delayed_trim, "--output-dir", dual_out, "--name", "Delayed and trimmed", "--no-auto-subtitles", success=False)
    assert b"Base MP4 has hidden frames after the cut. Use the untrimmed source." in blocked.stderr
    assert b"-f framecrc" not in blocked.stderr and not (dual_out / "Delayed and trimmed.mkv").exists()
    print("✓ Dual-track DV7 detects BL/EL out of order and preserves RPU and audio timing in a single MKV track", flush=True)

    dv8 = root / "No RPU was found - dv8.hevc"
    run(["dovi_tool", "-m", "2", "convert", "--discard", "-o", dv8, raw])
    replacement_options = ["--hevc", dv8, "--audio", "none", "--subtitles", "none", "--no-auto-subtitles", "--no-chapters", "--name", "Replacement", "--output-dir", root / "replacement"]
    preview = cli(args.sample, *replacement_options, "--format", "mkv", "--preview")
    passive_commands = [shlex.split(line[4:]) for line in preview.stdout.decode().splitlines() if line.startswith("  $ ")]
    assert [pathlib.Path(command[0]).name for command in passive_commands] == ["mkvmerge"]
    assert "DV sample" not in preview.stderr.decode()
    replacement_options += ["--format", "mp4"]
    preview = cli(args.sample, *replacement_options, "--preview")
    preview_commands = [shlex.split(line[4:]) for line in preview.stdout.decode().splitlines() if line.startswith("  $ ")]
    assert [pathlib.Path(command[0]).name for command in preview_commands] == ["mkvmerge", "ffmpeg"]
    prepared_path = pathlib.Path(preview_commands[0][preview_commands[0].index("-o") + 1])
    assert prepared_path.resolve().is_relative_to((root / "temp").resolve()) and prepared_path.name.endswith(".partial.mkv")
    assert not (root / "replacement").exists() and not prepared_path.exists()
    result = cli(args.sample, *replacement_options)
    executed = [shlex.split(line.split("] $ ", 1)[1]) for line in result.stderr.decode().splitlines() if (" / HEVC / mkvmerge] $ " in line or " / Mux / ffmpeg] $ " in line)]
    assert executed == preview_commands
    replaced = root / "replacement" / "Replacement.mp4"
    assert any(s.get("dv_profile") == 8 for s in probe(replaced)["streams"][0].get("side_data_list", []))
    prepared_video, = [pathlib.Path(value) for option, value in zip(executed[-1], executed[-1][1:])
                       if option == "-i" and pathlib.Path(value).resolve().is_relative_to((root / "temp").resolve())]
    assert prepared_video.suffix == ".mkv"
    assert not prepared_path.exists() and not prepared_video.exists()
    print("✓ Raw HEVC preview stays passive; explicit MP4 validates and preserves the replacement's DV8 profile", flush=True)
    dv8source = root / "DV8.Movie.2024.mkv"
    run(["mkvmerge", "-o", dv8source, "--default-duration", "0:24000/1001fps", dv8, "--no-video", base, "--language", "0:pol", pl])
    (root / "DV8.Movie.eng.srt").write_bytes(en.read_bytes())
    cli(dv8source, "--output-dir", root / "dv8")
    dv8mp4 = root / "dv8" / "DV8 Movie.mp4"
    info = probe(dv8mp4)
    assert any(s.get("dv_profile") == 8 for s in info["streams"][0].get("side_data_list", []))
    assert [s["codec_name"] for s in info["streams"]] == ["hevc", "ac3", "ac3", "mov_text", "mov_text"]
    assert video_hash(dv8source) == video_hash(dv8mp4)
    assert (root / "dv8" / "DV8 Movie.en.srt").read_bytes() == en.read_bytes()
    print("✓ DV8 + lossy defaults to MP4, preserving DV/video and copying external SRT", flush=True)
    sdr = root / "SDR.2024.mkv"
    run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=5", "-t", "2.4", "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=error", sdr])
    result = cli(sdr, "--format", "mp4", "--output-dir", root / "sdr", "--no-auto-subtitles")
    assert "Detecting profile from a 2 s sample." in result.stderr.decode() and (root / "sdr" / "SDR.mp4").exists()
    assert "Full DV check" not in result.stderr.decode()
    print("✓ Explicit MP4 uses a bounded HEVC profile sample without a full fallback scan", flush=True)

    batch_inputs = root / "batch-inputs"
    (batch_inputs / "nested").mkdir(parents=True)
    episode = batch_inputs / "A.Series.2024.S01E02.1080p.mkv"
    shutil.copyfile(base, episode)
    shutil.copyfile(base, batch_inputs / "nested" / "B.Film.2020.mkv")
    (batch_inputs / "Corrupt.mkv").write_bytes(b"not a movie")
    (batch_inputs / ".hidden.mkv").write_bytes(b"ignored")
    (batch_inputs / "A.Series.S01E02.pol.forced.srt").write_bytes(pl.read_bytes())
    batch_out = root / "batch-out"
    batch_command = [args.binary, "batch", batch_inputs, episode, "--config", config, "--output-dir", batch_out, "--subfolder"]
    preview = run([*batch_command, "--preview"], success=False)
    assert "Batch: 1 OK, 1 failed." in preview.stdout.decode() and not batch_out.exists()
    result = run(batch_command, success=False)
    episode_out = batch_out / "S01E02" / "A Series S01E02.mkv"
    assert "Batch: 1 OK, 1 failed." in result.stdout.decode()
    assert video_hash(episode_out) == video_hash(base)
    assert (episode_out.parent / "A Series S01E02.pl.forced.srt").read_bytes() == pl.read_bytes()
    assert probe(episode_out)["format"]["tags"]["title"] == "A Series S01E02"
    assert not (batch_out / "B Film").exists()
    before = episode_out.stat().st_mtime_ns
    result = run([*batch_command, "--recursive"], success=False)
    assert "Batch: 2 OK, 1 failed." in result.stdout.decode()
    assert (batch_out / "B Film" / "B Film.mkv").exists()
    assert episode_out.stat().st_mtime_ns == before and "Reusing completed remux" in result.stderr.decode()
    print("✓ Batch scans/deduplicates folders, continues after failure, copies SRT and resumes successful files", flush=True)

    collision_inputs = root / "collisions"; collision_inputs.mkdir()
    for name in ["Same.2001.mkv", "Same.2002.mkv", "Other.2024.mkv"]:
        shutil.copyfile(base, collision_inputs / name)
    collision_out = root / "collision-out"
    result = run([args.binary, "batch", collision_inputs, "--config", config, "--output-dir", collision_out], success=False)
    assert "Batch: 1 OK, 2 failed." in result.stdout.decode()
    assert "Output file conflict" in result.stderr.decode()
    assert (collision_out / "Other.mkv").exists() and not (collision_out / "Same.mkv").exists()
    print("✓ Batch rejects both conflicting names before writing, while processing unrelated files", flush=True)

    mixed_out = root / "mixed-batch"
    run([args.binary, "batch", base, dv8source, "--config", config, "--output-dir", mixed_out])
    assert (mixed_out / "base.mkv").exists() and (mixed_out / "DV8 Movie.mp4").exists()
    assert (mixed_out / "DV8 Movie.en.srt").read_bytes() == en.read_bytes()
    print("✓ Batch chooses MKV/MP4 independently per input with shared language/subtitle rules", flush=True)

    interrupt_mux([args.binary, "remux", args.sample, "--config", config, "--output-dir", root / "cancel", "--name", "Cancelled", "--subtitles", "none", "--no-auto-subtitles"])
    assert not (root / "cancel" / "Cancelled.mkv").exists()
    cli(args.sample, "--output-dir", root / "cancel", "--name", "Cancelled", "--subtitles", "none", "--no-auto-subtitles")
    print("✓ Cancellation returns 130, removes partial output and permits retry", flush=True)

    cancel_inputs = root / "batch-cancel-inputs"; cancel_inputs.mkdir()
    shutil.copyfile(args.sample, cancel_inputs / "A.First.2024.mkv")
    shutil.copyfile(base, cancel_inputs / "B.Next.2024.mkv")
    cancel_out = root / "batch-cancel"
    cancel_command = [args.binary, "batch", cancel_inputs, "--config", config, "--output-dir", cancel_out, "--no-auto-subtitles"]
    interrupt_mux(cancel_command)
    assert not (cancel_out / "A First.mkv").exists() and not (cancel_out / "B Next.mkv").exists()
    run(cancel_command)
    assert (cancel_out / "A First.mkv").exists() and (cancel_out / "B Next.mkv").exists()
    print("✓ Batch cancellation returns 130, skips the next file and permits retry", flush=True)
finally:
    shutil.rmtree(root)
