"""Check native interpolation and resources in a relocated macOS app bundle."""
import json
import os
import plistlib
import shutil
import subprocess
import tempfile
from pathlib import Path

repo = Path(__file__).resolve().parents[1]
build = Path(os.environ.get("DOVI_REMUXER_BUILD_ROOT") or repo / ".build").resolve()
app = build / "Dovi Remuxer.app"
resource = app / "Contents/Resources/DoviRemuxer_DoviRemuxerCore.bundle"
catalog = resource / "en.lproj/Localizable.strings"
with (app / "Contents/Info.plist").open("rb") as file:
    info = plistlib.load(file)
assert info["CFBundleExecutable"] == "dovi_remuxer"
assert info["CFBundleName"] == info["CFBundleDisplayName"] == "Dovi Remuxer"
assert info["CFBundleIdentifier"] == "pl.chire.doviremuxer"
release = (repo / "Sources/DoviRemuxerCore/Resources/Release.txt").read_text().strip()
assert info["CFBundleShortVersionString"] == release + ".0.0" and info["CFBundleVersion"] == release
assert (resource / "Release.txt").read_text().strip() == release
assert info["CFBundleDevelopmentRegion"] == "en"
assert "en" in info["CFBundleLocalizations"]
entries = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(catalog)]))
assert entries["Ready"] == "Ready" and entries["Beside source"] == "Beside source"

binary = build / "build/debug/DoviRemuxerCoreChecks"
assert subprocess.check_output([str(binary), "--application-identity"], text=True).splitlines() == ["Dovi Remuxer", "dovi_remuxer", "dovi_remuxer v" + release]
expected = ["Ready", "Frames: 1234", "Beside source", "Beside source", "Missing input: Zażółć.mkv", "50% complete"]
assert subprocess.check_output([str(binary), "--localization-probe", "-AppleLocale", "en_US"], text=True).splitlines() == expected

with tempfile.TemporaryDirectory(prefix="localization-check-", dir=build) as temp:
    contents = Path(temp) / "Fixture.app/Contents"
    (contents / "MacOS").mkdir(parents=True)
    shutil.copyfile(binary, contents / "MacOS/DoviRemuxerCoreChecks")
    (contents / "MacOS/DoviRemuxerCoreChecks").chmod(0o755)
    info["CFBundleExecutable"] = "DoviRemuxerCoreChecks"
    with (contents / "Info.plist").open("wb") as file:
        plistlib.dump(info, file)
    bundled = contents / "Resources" / resource.name
    shutil.copytree(resource, bundled)
    (bundled / "Release.txt").write_text("42\n")
    assert subprocess.check_output([str(contents / "MacOS/DoviRemuxerCoreChecks"), "--application-identity"], text=True).splitlines() == ["Dovi Remuxer", "dovi_remuxer", "dovi_remuxer v42"]
    # Distinct fixture values prove that the packaged bundle wins over the checkout.
    translations = {
        "Ready": "Resource loaded",
        "Frames: %lld": "Resource frame count: %lld",
        "Beside source": "Next to input",
        "Missing input: %@": "Input from resources: %@",
        "50% complete": "50% complete",
    }
    quote = lambda value: json.dumps(value, ensure_ascii=False)
    (bundled / "en.lproj/Localizable.strings").write_text("\n".join(f"{quote(k)} = {quote(v)};" for k, v in translations.items()))
    output = subprocess.check_output([str(contents / "MacOS/DoviRemuxerCoreChecks"), "--localization-probe"], text=True)
    assert output.splitlines() == ["Resource loaded", "Resource frame count: 1234", "Next to input", "Beside source", "Input from resources: Zażółć.mkv", "50% complete"], output

    # A future locale must be selected by macOS without a custom language switch.
    french = bundled / "fr.lproj"
    french.mkdir()
    translations.update({"Ready": "Prêt", "Frames: %lld": "Trames : %lld", "Beside source": "À côté de la source"})
    (french / "Localizable.strings").write_text("\n".join(f"{quote(k)} = {quote(v)};" for k, v in translations.items()))
    info["CFBundleLocalizations"] = ["en", "fr"]
    with (contents / "Info.plist").open("wb") as file:
        plistlib.dump(info, file)
    output = subprocess.check_output([str(contents / "MacOS/DoviRemuxerCoreChecks"), "--localization-probe", "-AppleLanguages", "(fr)"], text=True)
    assert output.splitlines()[:4] == ["Prêt", "Trames : 1234", "À côté de la source", "Beside source"], output

print("Localization checks passed: packaged resources, native language selection, interpolation, source names and stable configuration values")
