from pathlib import Path
import argparse
import hashlib
import json
import os
import shutil
import shlex
import subprocess
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

def run(command, timeout=120, **kwargs):
    return subprocess.run([str(x) for x in command], check=True, timeout=timeout, **kwargs)

# Longest first, so that they do not extend the end of a full run.
SUITES = {
    "subtitles": "subtitle workshop",
    "models": "models without native controls: submission, shared sources, working files",
    "model-sessions": "models when tools, sources or settings change during a read",
    "hybrid-l5": "L5 inspection in Hybrid and Remux",
    "info": "Info workspace with real reports, cuts and plots",
    "settings": "saved defaults, Settings layout, cleanup and working directories",
    "remux": "Remux workspace from drops to real output, command previews",
    "check": "Check workspace, automatic checks and freshness",
    "hybrid": "Hybrid and Generate journeys with real output",
    "l5": "L5 detection, samples and preview",
    "sources": "source expansion, shared analysis and folder discovery",
    "info-layout": "Info placeholders, plots menu and RPU Compare",
    "queue": "queue, cancellation and quitting",
    "remux-rpu": "Remux RPU rules on a generated DV8 movie",
    "watcher": "Watcher",
    "hybrid-tracks": "Hybrid tracks, chapters and replacement cancellation",
    "export": "Export workspace and review",
    "log": "log size, scrolling and Follow",
    "background": "background work on real Dolby Vision media",
}
# The only suite that needs the real pointer and focus, so it runs alone at the end.
POINTER_SUITE = "hover-help"
NO_FIXTURES = {"log", "hover-help", "remux-rpu"}

repo = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(
    description="Check the real SwiftUI app with isolated media fixtures (debug build, unlocked macOS desktop).",
    formatter_class=argparse.RawDescriptionHelpFormatter,
    epilog="Suites:\n" + "\n".join(f"  {name:15} {text}" for name, text in {**SUITES, POINTER_SUITE: "hover help; moves the real pointer and takes focus"}.items()))
parser.add_argument("suites", nargs="*", metavar="SUITE", choices=[*SUITES, POINTER_SUITE, []], help="Suites to run; all of them by default.")
parser.add_argument("--temp-root", type=Path, required=True)
parser.add_argument("--sample", type=Path, help="Real DV movie (read only). Without it, checks of real Dolby Vision media are skipped and listed.")
parser.add_argument("--build-root", type=Path, default=Path(os.environ.get("DOVI_REMUXER_BUILD_ROOT") or repo / ".build"))
parser.add_argument("--jobs", type=int, default=5, help="Suites to run at a time.")
parser.add_argument("--snapshots", action="store_true", help="Save window images beside the test binary.")
args = parser.parse_args()
build_root = args.build_root.resolve()
build = (build_root / "build/debug").resolve()
objects_file = build / "dovi_remuxer.product/Objects.LinkFileList"
if not objects_file.exists():
    parser.error("Run bash Tools/build.sh first (debug configuration).")
objects = [path for path in shlex.split(objects_file.read_text()) if Path(path).name != "App.swift.o"]
binary = build / "DoviRemuxerAppChecks"
sources = [*sorted((repo / "Tests/DoviRemuxerAppChecks").rglob("*.swift")), repo / "Tests/DoviRemuxerCoreChecks/RPUFixtures.swift"]
# Compiling takes longer than most suites, so reuse the binary while its inputs are unchanged.
fingerprint = hashlib.sha256("\n".join(f"{path}|{Path(path).stat().st_mtime_ns}|{Path(path).stat().st_size}"
                                       for path in [Path(__file__).resolve(), *sources, *objects]).encode()).hexdigest()
stamp = build / "DoviRemuxerAppChecks.inputs"
if not binary.exists() or not stamp.exists() or stamp.read_text() != fingerprint:
    stamp.unlink(missing_ok=True)
    binary.unlink(missing_ok=True)
    # Incremental compilation in parallel batches needs a fixed place for each file's output.
    intermediates = build / "DoviRemuxerAppChecks.build"
    intermediates.mkdir(exist_ok=True)
    outputs = {str(path): {kind: str(intermediates / f"{path.stem}.{suffix}") for kind, suffix in
                           [("object", "o"), ("swift-dependencies", "swiftdeps"), ("diagnostics", "dia")]} for path in sources}
    output_map = intermediates / "output-file-map.json"
    output_map.write_text(json.dumps(outputs | {"": {"swift-dependencies": str(intermediates / "module.swiftdeps")}}))
    run(["swiftc", "-j", str(os.cpu_count()), "-incremental", "-enable-batch-mode", "-output-file-map", output_map,
         "-target", "arm64-apple-macos15.0", "-parse-as-library", "-module-name", "DoviRemuxerAppChecks",
         "-module-cache-path", build_root / "modules", "-I", build / "Modules", *sources, *objects, "-o", binary])
    stamp.write_text(fingerprint)

def prepare_media_fixtures(root):
    run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x128:rate=24", "-frames:v", "6", "-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le", root / "generate.mov"])
    a = root / "A.2024.mkv"
    base = root / "base.mkv"
    run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=5", "-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "0.4", "-map", "0:v", "-map", "1:a", "-map", "1:a", "-c:v", "libx264", "-c:a", "aac", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=pol", base])
    attachment = root / "attachment.txt"
    attachment.write_text("attachment payload")
    run(["mkvmerge", "--quiet", "-o", a, "--attachment-mime-type", "text/plain", "--attach-file", attachment, base])
    for filename in ["B.2023.mp4", "C.2022.ts"]:
        run(["ffmpeg", "-v", "error", "-i", base, "-c", "copy", root / filename])
    (root / "alias.mp4").symlink_to(root / "B.2023.mp4")
    (root / "Extra.pl.srt").write_text("1\n00:00:00,000 --> 00:00:00,400\nPolski\n")
    run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=white:size=96x64:rate=5", "-vf", "pad=128:96:12:8:black", "-t", "4", "-c:v", "libx264", "-crf", "0", "-g", "5", "-keyint_min", "5", "-sc_threshold", "0", root / "l5-bars.mkv"])
    run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=25", "-t", "1", "-c:v", "libx265", "-x265-params", "pools=1:frame-threads=1:log-level=error", "-f", "hevc", root / "replacement.HEVC"])
    shutil.copyfile(root / "replacement.HEVC", root / "replacement2.hevc")
    for folder in ["one/child", "only-nested/child", "many"]:
        (root / folder).mkdir(parents=True)
    for filename in ["one/Only.2024.mkv", "one/child/Nested.mkv", "only-nested/child/Nested.mkv", "many/First.mkv", "many/Second.mkv"]:
        shutil.copyfile(a, root / filename)
    # Delay only the mux process, keeping metadata and the real tool intact.
    # This gate makes stop/order checks deterministic even on tiny fixtures.
    wrapper = root / "gate-mkvmerge.py"
    wrapper.write_text("#!" + shutil.which("python3") + "\n" + """import os, signal, sys, time
from pathlib import Path
root = Path(__file__).parent
args = sys.argv[1:]
def event(kind):
    with (root / "gate.events").open("a") as trace:
        trace.write(kind + " " + str(os.getpid()) + "\\n")
def stop(signum, frame):
    event("exit")
    sys.exit(130)
if "-J" in args and (root / "identify.delay").exists():
    time.sleep(1 if args[-1].endswith("C.2022.ts") else 0.1)
if "-o" in args and (root / "gate.fail-once").exists():
    (root / "gate.fail-once").unlink()
    print("controlled mux failure", file=sys.stderr, flush=True)
    sys.exit(2)
if "-o" in args and (root / "gate.hold").exists():
    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    event("start")
    print("controlled tool output", flush=True)
    deadline = time.monotonic() + 15
    while (root / "gate.hold").exists():
        if time.monotonic() > deadline:
            sys.exit(2)
        time.sleep(0.02)
""" + "os.execv(" + repr(shutil.which("mkvmerge")) + ", [\"mkvmerge\", *args])\n")
    wrapper.chmod(0o755)
    # Hold only a replacement input's metadata read, preserving real ffprobe for all other inputs.
    probe_gate = root / "gate-ffprobe.py"
    probe_gate.write_text("#!" + shutil.which("python3") + "\n" + """import os, sys, time
from pathlib import Path
root = Path(__file__).parent
if sys.argv[-1] == str(root / "Replacement cancellation.mkv") and (root / "probe.hold").exists():
    (root / "probe.started").touch()
    while (root / "probe.hold").exists():
        time.sleep(0.02)
""" + "os.execv(" + repr(shutil.which("ffprobe")) + ", [\"ffprobe\", *sys.argv[1:]])\n")
    probe_gate.chmod(0o755)
    report_gate = root / "gate-mediainfo.py"
    report_gate.write_text("#!" + shutil.which("python3") + "\n" + """import os, sys, time
from pathlib import Path
root = Path(__file__).parent
if len(sys.argv) == 2 and (root / "report.hold").exists():
    (root / "report.started").touch()
    while (root / "report.hold").exists():
        time.sleep(0.02)
""" + "os.execv(" + repr(shutil.which("mediainfo")) + ", [\"mediainfo\", *sys.argv[1:]])\n")
    report_gate.chmod(0o755)


def run_suite(suite):
    with tempfile.TemporaryDirectory(prefix="gui-check-", dir=args.temp_root) as temp:
        root = Path(temp)
        if suite not in NO_FIXTURES:
            prepare_media_fixtures(root)
        config = root / "config.json"
        config.write_text(json.dumps({
            "create_subfolder": True,
            "remember_output_directory": False,
            "temp_directories": [str(root / "temp")],
            "storage": {"app_data_directories": [str(root / "app-data")]},
        }))
        env = dict(os.environ, DOVI_REMUXER_CONFIG=str(config), DOVI_REMUXER_SNAPSHOTS="1" if args.snapshots else "0", LC_ALL="C", LANG="C")
        sample = [args.sample.resolve()] if args.sample else []
        return run([binary, root, suite, *sample], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout


skipped = []


def attempt(suite):
    start = time.monotonic()
    try:
        output = run_suite(suite)
        skipped.extend(line.removeprefix("SKIP: ") for line in output.splitlines() if line.startswith("SKIP: "))
        # A single suite also lists what it checked.
        print((output if len(suites) == 1 else "") + f"Passed GUI suite {suite} ({time.monotonic() - start:.0f} s)", flush=True)
        return True
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        output = error.stdout or ""
        print(f"{output if isinstance(output, str) else output.decode(errors='replace')}Failed GUI suite {suite}: {error}", flush=True)
        return False


suites = args.suites or [*SUITES, POINTER_SUITE]
parallel = [suite for suite in SUITES if suite in suites]
with ThreadPoolExecutor(max_workers=args.jobs) as pool:
    results = dict(zip(parallel, pool.map(attempt, parallel)))
if POINTER_SUITE in suites:
    results[POINTER_SUITE] = attempt(POINTER_SUITE)
if skipped:
    print("Skipped:\n" + "\n".join("  " + reason for reason in dict.fromkeys(skipped)), flush=True)
if failures := [suite for suite, passed in results.items() if not passed]:
    raise SystemExit("Failed GUI suites: " + ", ".join(failures))
