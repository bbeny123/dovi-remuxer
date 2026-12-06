"""Check the packaged app's real process and macOS application identity."""
import ctypes
import json
import os
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
build = Path(os.environ.get("DOVI_REMUXER_BUILD_ROOT") or repo / ".build").resolve()
app = build / "Dovi Remuxer.app"
with tempfile.TemporaryDirectory(prefix="app-identity-", dir=build) as directory:
    root = Path(directory)
    config = root / "config.json"
    config.write_text(json.dumps({
        "temp_directories": [str(root / "temp")],
        "storage": {"app_data_directories": [str(root / "app-data")]},
    }))
    env = dict(os.environ, DOVI_REMUXER_CONFIG=str(config))
    with (root / "application.log").open("w") as log:
        process = subprocess.Popen([app / "Contents/MacOS/dovi_remuxer", "-ApplePersistenceIgnoreState", "YES"], env=env, stdout=log, stderr=log)
        try:
            probe = f'''import AppKit
let deadline = Date().addingTimeInterval(10)
var application: NSRunningApplication?
repeat {{
    application = NSRunningApplication(processIdentifier: {process.pid})
    if application?.isFinishedLaunching == true {{ break }}
    Thread.sleep(forTimeInterval: 0.05)
}} while Date() < deadline
precondition(application?.isFinishedLaunching == true, "Application did not launch")
precondition(application?.localizedName == "Dovi Remuxer", "Wrong macOS application name")
precondition(application?.bundleIdentifier == "pl.chire.doviremuxer", "Wrong bundle identifier")
precondition(application?.executableURL?.lastPathComponent == "dovi_remuxer", "Wrong executable")
'''
            subprocess.run(["swift", "-module-cache-path", str(build / "modules"), "-e", probe], check=True, timeout=60)
            assert process.poll() is None, (root / "application.log").read_text()
            libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
            libproc.proc_name.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
            libproc.proc_name.restype = ctypes.c_int
            name = ctypes.create_string_buffer(1024)
            assert libproc.proc_name(process.pid, name, len(name)) > 0
            assert name.value.decode() == "dovi_remuxer", name.value
        finally:
            process.terminate()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill(); process.wait()
print("Application identity passed: Dovi Remuxer / pl.chire.doviremuxer / OS process dovi_remuxer")
