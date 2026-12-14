"""Check the signed public APKs' native provider packaging, not OAuth behavior."""

import io
import re
import struct
import sys
import zipfile
from pathlib import Path

CREDENTIALS = "META-INF/androidx.credentials_credentials-play-services-auth.version"
GOOGLE_ID = "googleid.properties"
PLAY_AUTH = "play-services-auth.properties"
PROVIDER = b"Landroidx/credentials/playservices/"
DEX_NAME = re.compile(r"classes(?:[2-9]|[1-9][0-9]+)?[.]dex")


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def inspect_apk(source, google):
    with zipfile.ZipFile(source) as archive:
        names = archive.namelist()
        require(len(names) == len(set(names)), "duplicate APK members")
        require(archive.testzip() is None, "APK CRC check failed")
        require("AndroidManifest.xml" in names and archive.read("AndroidManifest.xml"),
                "missing or empty Android manifest")
        dex_names = [name for name in names if DEX_NAME.fullmatch(name)]
        require("classes.dex" in dex_names, "missing primary DEX")
        native_provider = False
        for name in dex_names:
            data = archive.read(name)
            require(len(data) >= 112 and re.fullmatch(rb"dex\n[0-9]{3}\x00", data[:8])
                    and struct.unpack_from("<I", data, 32)[0] == len(data),
                    f"invalid or incomplete DEX: {name}")
            native_provider |= PROVIDER in data
        expected = (CREDENTIALS, GOOGLE_ID, PLAY_AUTH)
        # Match extras too, e.g. play-services-auth-base.properties. The
        # Credential Manager core library is shared; only its GMS adapter is not.
        def google_metadata(name):
            leaf = name.rsplit("/", 1)[-1].lower()
            return (name in expected or leaf.startswith("play-services-auth")
                    or leaf.startswith("googleid.") or "credentials-play-services-auth" in leaf)

        markers = [name for name in names if google_metadata(name)]
        if google:
            require(all(name in names and archive.read(name) for name in expected),
                    "Google controls are missing or empty")
            require(native_provider, "Google native provider DEX marker is missing")
        else:
            require(not markers and not native_provider,
                    "No-Google APK unexpectedly contains native provider markers")


def self_test():
    def apk(*, provider=False, markers=(), dex=True, valid=True, secondary=False):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            archive.writestr("AndroidManifest.xml", b"test-only manifest")
            if dex:
                def make(payload):
                    header = bytearray(112)
                    header[:8] = b"dex\n035\x00"
                    struct.pack_into("<I", header, 32, 112 + len(payload))
                    return header + payload

                archive.writestr("classes.dex", make(PROVIDER if provider and not secondary else b""))
                if secondary:
                    archive.writestr("classes2.dex", make(PROVIDER))
                if not valid:
                    archive.writestr("classes3.dex", b"not a DEX")
            for name in markers:
                archive.writestr(name, b"test marker")
        return buf.getvalue()

    standard = (CREDENTIALS, GOOGLE_ID, PLAY_AUTH)
    inspect_apk(io.BytesIO(apk(provider=True, markers=standard)), True)
    inspect_apk(io.BytesIO(apk()), False)
    cases = [
        (b"not ZIP", False),
        (apk(dex=False), False),
        (apk(valid=False), False),
        (apk(markers=standard), True),
        (apk(provider=True), True),
        (apk(provider=True), False),
        (apk(secondary=True), False),
        (apk(markers=(PLAY_AUTH,)), False),
        (apk(markers=("META-INF/play-services-auth-base.properties",)), False),
    ]
    for contents, google in cases:
        try:
            inspect_apk(io.BytesIO(contents), google)
        except (ValueError, zipfile.BadZipFile):
            continue
        raise AssertionError("bad APK fixture passed")
    print(f"PASS two positive APK controls and {len(cases)} negative controls")


def main(arg):
    if arg == "--self-test":
        self_test()
        return
    root = Path(arg)
    for version in ("v1.0.0a1.12", "v1.0.0a1.13"):
        for google in (True, False):
            flavor = "Google" if google else "No-Google"
            suffix = "" if google else "-nogoogle"
            apk = root / f"otpanda-android{suffix}-{version}.apk"
            inspect_apk(apk, google)
            print(f"PASS {version} {flavor}: APK and all DEX files readable; native provider markers "
                  f"{'present' if google else 'absent'}")


if __name__ == "__main__":
    main(sys.argv[1])
