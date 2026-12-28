import os, re, sys

build_src = sys.argv[1]
app_src = os.path.join(build_src, "App", "Sources")

# 1. Stub GeneratedAssetSymbols for HanafudaCard (loads real image from prebuilt Assets.car)
asset_stub = os.path.join(app_src, "GeneratedAssetSymbols_xtool.swift")
with open(asset_stub, "w", encoding="utf-8") as f:
    f.write(
        "import DeveloperToolsSupport\n"
        "import Foundation\n\n"
        "extension ImageResource {\n"
        '    static let hanafudaCard = ImageResource(name: "HanafudaCard", bundle: .main)\n'
        "}\n"
    )

# 2. Add explicit `= nil` on optional @Entry properties (OpenAppleMacros requires it)
pat = re.compile(
    r"(@Entry[ \t]+(?:(?:public|internal|fileprivate|private)[ \t]+)?var[ \t]+\w+[ \t]*:[ \t]*[^=\n{]+?\?)([ \t]*(?://.*)?$)",
    re.MULTILINE,
)
pat_nl = re.compile(
    r"(@Entry[ \t]*\r?\n[ \t]*(?:(?:public|internal|fileprivate|private)[ \t]+)?var[ \t]+\w+[ \t]*:[ \t]*[^=\n{]+?\?)([ \t]*(?://.*)?$)",
    re.MULTILINE,
)

for dirpath, _, filenames in os.walk(app_src):
    for fn in filenames:
        if not fn.endswith(".swift"):
            continue
        fp = os.path.join(dirpath, fn)
        with open(fp, "r", encoding="utf-8") as f:
            txt = f.read()
        if "@Entry" not in txt:
            continue
        new_txt, n1 = pat.subn(r"\1 = nil\2", txt)
        new_txt, n2 = pat_nl.subn(r"\1 = nil\2", new_txt)
        if n1 + n2 > 0:
            with open(fp, "w", encoding="utf-8") as f:
                f.write(new_txt)
            print(f"Patched {n1 + n2} optional @Entry default(s) in {fp}")
