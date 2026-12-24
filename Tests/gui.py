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

repo = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description="Check real SwiftUI input flow with isolated media fixtures (debug build; unlocked macOS desktop for mouse/focus checks).")
parser.add_argument("--temp-root", type=Path, required=True)
parser.add_argument("--sample", type=Path, help="Optional real DV movie for Info/RPU GUI checks (read only).")
parser.add_argument("--build-root", type=Path, default=Path(os.environ.get("DOVI_REMUXER_BUILD_ROOT") or repo / ".build"))
suite = parser.add_mutually_exclusive_group()
suite.add_argument("--all", action="store_true", help="Run the main journey and its companion regression suites, three at a time. Without --sample, list the skipped checks at the end.")
suite.add_argument("--background-only", action="store_true", help="Run background-operation regressions without mouse/focus checks (requires --sample).")
suite.add_argument("--models-only", action="store_true", help="Check models and programmatic views without mouse or focus checks.")
suite.add_argument("--log-layout-only", action="store_true", help="Check native log sizing across navigation without foreground interaction.")
suite.add_argument("--log-follow-only", action="store_true", help="Check native log scrolling and Follow settings.")
suite.add_argument("--hover-help-only", action="store_true", help="Check that visible hover help preserves first-click actions and text-field focus.")
suite.add_argument("--subtitles-only", action="store_true", help="Run the subtitle workshop journeys only.")
suite.add_argument("--subtitle-viewport-only", action="store_true", help="Check native subtitle scrolling and view recreation without mouse/focus interaction.")
suite.add_argument("--folders-model-only", action="store_true", help="Check shared folder discovery without mouse/focus interaction.")
suite.add_argument("--folders-only", action="store_true", help="Check folder discovery, automatic Subfolders and manual checkbox overrides.")
suite.add_argument("--settings-only", action="store_true", help="Check persistent defaults and the responsive Settings interface.")
suite.add_argument("--detection-only", action="store_true", help="Check inherited metadata and single-source expansion across workspaces.")
suite.add_argument("--export-review-only", action="store_true", help="Check Export analysis, filters, diagnostics and Remux shared validation.")
suite.add_argument("--commands-only", action="store_true", help="Check asynchronous Remux command previews for multiple sources.")
suite.add_argument("--sources-only", action="store_true", help="Check shared sources, independent comparison, Auto/manual selections and donor roles.")
suite.add_argument("--hybrid-only", action="store_true", help="Check the merged workspace, real Generate output, ProRes reuse and replacement cancellation.")
suite.add_argument("--hybrid-tracks-only", action="store_true", help="Check Hybrid track defaults, section resets, donor timing and Quick/Full alignment.")
suite.add_argument("--hybrid-l5-only", action="store_true", help="Check Hybrid L5 inspection sheets, cached samples and independent output/analysis settings.")
suite.add_argument("--queue-only", action="store_true", help="Check scoped cancellation, extraction batches and native Queue/footer controls.")
suite.add_argument("--comparison-only", action="store_true")
suite.add_argument("--remux-only", action="store_true", help="Check unified Remux editing, validation and real queue output.")
suite.add_argument("--check-only", action="store_true", help="Check shared metadata, cache-only navigation, explicit RPU work and cancellation.")
suite.add_argument("--info-placeholder-only", action="store_true", help="Check Info tab transitions and cached-report placeholders.")
suite.add_argument("--l5-only", action="store_true", help="Run L5 auto detection and sample review journeys only.")
suite.add_argument("--l5-model-only", action="store_true", help="Run L5 workspace state and rendering checks without foreground mouse checks.")
suite.add_argument("--remux-rpu-only", action="store_true", help="Check Remux RPU rules and real L5 detection on a generated DV8 fixture.")
suite.add_argument("--shared-analysis-only", action="store_true", help="Check shared source metadata and report prefetch.")
args = parser.parse_args()
if args.background_only and not args.sample:
    parser.error("--background-only requires --sample")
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
    run(["swiftc", "-target", "arm64-apple-macos15.0", "-parse-as-library", "-module-cache-path", build_root / "modules", "-I", build / "Modules", *sources, *objects, "-o", binary])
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
    time.sleep(2 if args[-1].endswith("C.2022.ts") else 0.1)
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


def run_suite(mode, capture=False):
    with tempfile.TemporaryDirectory(prefix="smart-drop-check-", dir=args.temp_root) as temp:
        root = Path(temp)
        if mode not in {"--log-layout-only", "--log-follow-only", "--hover-help-only", "--subtitle-viewport-only", "--remux-rpu-only"}:
            prepare_media_fixtures(root)
        config = root / "config.json"
        config.write_text(json.dumps({
            "create_subfolder": True,
            "remember_output_directory": False,
            "temp_directories": [str(root / "temp")],
            "storage": {"app_data_directories": [str(root / "app-data")]},
        }))
        env = dict(os.environ, DOVI_REMUXER_CONFIG=str(config), LC_ALL="C", LANG="C")
        timeout = 300 if mode in {None, "--models-only"} else 120
        sample = [args.sample.resolve()] if args.sample else []
        return run([binary, root, *sample, *([mode] if mode else [])], env=env, timeout=timeout,
            **({"stdout": subprocess.PIPE, "stderr": subprocess.STDOUT, "text": True} if capture else {}))


mode = next(("--" + name.replace("_", "-") for name, enabled in vars(args).items() if name.endswith("_only") and enabled), None)
if args.all:
    skipped = []

    def attempt(mode):
        group = mode or "main"
        start = time.monotonic()
        try:
            output = run_suite(mode, capture=True).stdout
            skipped.extend(line.removeprefix("SKIP: ") for line in output.splitlines() if line.startswith("SKIP: "))
            print(f"Passed GUI suite {group} ({time.monotonic() - start:.0f} s)", flush=True)
            return None
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            output = error.stdout or ""
            print(f"{output if isinstance(output, str) else output.decode(errors='replace')}Failed GUI suite {group}: {error}", flush=True)
            return group

    # Other focused modes rerun checks from the main journey or these companions. Longest first.
    suites = [None, "--models-only", "--background-only", "--subtitles-only", "--hybrid-l5-only", "--settings-only", "--check-only",
              "--detection-only", "--info-placeholder-only", "--queue-only", "--commands-only", "--hybrid-tracks-only", "--folders-only",
              "--comparison-only", "--remux-rpu-only", "--export-review-only", "--log-follow-only", "--log-layout-only"]
    if not args.sample:
        suites.remove("--background-only")
        skipped.append("--background-only requires --sample")
    with ThreadPoolExecutor(max_workers=3) as pool:
        results = list(pool.map(attempt, suites))
    # The only suite that needs the real pointer and focus.
    results.append(attempt("--hover-help-only"))
    if skipped:
        print("Skipped:\n" + "\n".join("  " + reason for reason in dict.fromkeys(skipped)), flush=True)
    failures = [group for group in results if group]
    if failures:
        raise SystemExit("Failed GUI suites: " + ", ".join(failures))
else:
    run_suite(mode)
