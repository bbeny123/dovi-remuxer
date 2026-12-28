"""Check that the packaged app opens its window under its real macOS and process identity."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
build = Path(os.environ.get("DOVI_REMUXER_BUILD_ROOT") or repo / ".build").resolve()
app = build / "Dovi Remuxer.app"
# Loaded into the app, so that it neither takes the focus nor shows its window.
probe_source = """
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <libproc.h>
static void replace(Class type, SEL selector, id block) {
    method_setImplementation(class_getInstanceMethod(type, selector), imp_implementationWithBlock(block));
}
__attribute__((constructor)) static void start(void) {
    replace(NSApplication.class, @selector(activateIgnoringOtherApps:), ^(id app, BOOL force) {});
    SEL order = @selector(makeKeyAndOrderFront:);
    void (*show)(id, SEL, id) = (void *)class_getMethodImplementation(NSWindow.class, order);
    replace(NSWindow.class, order, ^(NSWindow *window, id sender) { window.alphaValue = 0; show(window, order, sender); });
    [NSTimer scheduledTimerWithTimeInterval:0.02 repeats:YES block:^(NSTimer *timer) {
        NSRunningApplication *app = NSRunningApplication.currentApplication;
        NSUInteger shown = [NSApp.windows indexOfObjectPassingTest:^(NSWindow *window, NSUInteger i, BOOL *stop) { return window.visible; }];
        if (!app.finishedLaunching || shown == NSNotFound) return;
        char process[1024] = "";
        proc_name(getpid(), process, sizeof process);
        printf("%s\\n%s\\n%s\\n%s\\n", app.localizedName.UTF8String, app.bundleIdentifier.UTF8String, NSApp.windows[shown].title.UTF8String, process);
        exit(0);
    }];
}
"""
with tempfile.TemporaryDirectory(prefix="app-identity-", dir=build) as directory:
    root = Path(directory)
    config = root / "config.json"
    config.write_text(json.dumps({
        "temp_directories": [str(root / "temp")],
        "storage": {"app_data_directories": [str(root / "app-data")]},
    }))
    probe = root / "probe.dylib"
    subprocess.run(["clang", "-dynamiclib", "-fobjc-arc", "-framework", "AppKit", "-x", "objective-c", "-", "-o", probe],
                   input=probe_source, text=True, check=True, timeout=60)
    result = subprocess.run([app / "Contents/MacOS/dovi_remuxer", "-ApplePersistenceIgnoreState", "YES"], capture_output=True, text=True, timeout=20,
                            env=dict(os.environ, DOVI_REMUXER_CONFIG=str(config), DYLD_INSERT_LIBRARIES=str(probe)))
assert result.stdout.splitlines() == ["Dovi Remuxer", "pl.chire.doviremuxer", "Dovi Remuxer", "dovi_remuxer"], result
print("Application identity passed: Dovi Remuxer / pl.chire.doviremuxer / OS process dovi_remuxer")
