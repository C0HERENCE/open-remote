#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

# Builds the Flutter web client for the signal server to serve at "/":
#   open-remote signal -flutter-web-dir "$PWD/.build/web" …
set -euo pipefail
cd "$(dirname "$0")/.."
output="${1:-$PWD/.build/web}"
flutter="${FLUTTER:-flutter}"
[ -x .build/toolchains/flutter/bin/flutter ] && [ -z "${FLUTTER:-}" ] && flutter="$PWD/.build/toolchains/flutter/bin/flutter"
cd apps/openremote
"$flutter" build web --release --csp --no-web-resources-cdn \
  --dart-define=OPENREMOTE_SAME_ORIGIN=true --base-href / --output "$output"

# The icon tree shaker keeps fonts whole when no icon uses them. The app draws
# rounded symbols only. The CanvasKit symbol files are for debugging.
# HarmonyOS Sans is 32 MB and may not be cut down, so the web client gets two
# small Noto Sans SC weights under the same family name. Flutter fetches the
# slices for rarer Chinese characters only when a page shows one.
root="$(cd ../.. && pwd)"
slices="$root/.build/web-font-slices"
mkdir -p "$slices"
sdk="$("$flutter" --version --machine | python3 -c 'import json,sys; print(json.load(sys.stdin)["flutterRoot"])')"
python3 - "$output" "$slices" "$sdk" <<'PY'
import json, pathlib, re, shutil, subprocess, sys
slices, sdk = pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
root = pathlib.Path(sys.argv[1]); assets = root / 'assets'
unused = {'MaterialSymbolsOutlined.ttf', 'MaterialSymbolsSharp.ttf'}
manifest = assets / 'FontManifest.json'
fonts = json.loads(manifest.read_text())
kept = [f for f in fonts if not all(pathlib.PurePosixPath(x['asset']).name in unused for x in f['fonts'])]
assert any('MaterialSymbolsRounded' in f['family'] for f in kept)
harmony = next(f for f in kept if 'HarmonyOS' in f['family'])
folder = pathlib.PurePosixPath(harmony['fonts'][0]['asset']).parent
for font in harmony['fonts']:
    (assets / font['asset']).unlink()
harmony['fonts'] = []
for name, weight in (('Regular', 400), ('SemiBold', 600)):
    asset = folder / f'NotoSansSC-{name}.ttf'
    shutil.copyfile(f'web_fonts/NotoSansSC-{name}.ttf', assets / asset)
    harmony['fonts'].append({'asset': str(asset), 'weight': weight})
manifest.write_text(json.dumps(kept))

data = sdk / 'engine/src/flutter/lib/web_ui/lib/src/engine/font_fallback_data.dart'
paths = sorted(set(re.findall(r"'(notosanssc/[^']+)'", data.read_text())))
assert paths, 'no Noto Sans SC slices in this Flutter version'
missing = [p for p in paths if not (slices / p).is_file()]
if missing:
    lines = ''.join(f'url=https://fonts.gstatic.com/s/{p}\noutput={slices / p}.part\n' for p in missing)
    subprocess.run(['curl', '-fsS', '--retry', '3', '--create-dirs', '-Z', '--parallel-max', '12', '-K', '-'],
                   input=lines, text=True, check=True)
    for p in missing:
        (slices / f'{p}.part').rename(slices / p)
for p in paths:
    target = root / 'font-slices' / p
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(slices / p, target)
shutil.copyfile('assets/legal/Noto-Sans-SC.txt', root / 'font-slices/OFL.txt')
for path in assets.rglob('MaterialSymbols*.ttf'):
    if path.name in unused:
        path.unlink()
for path in root.rglob('*.js.symbols'):
    path.unlink()
PY
