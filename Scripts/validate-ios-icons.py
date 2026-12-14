#!/usr/bin/env python3
"""Verify the selected iOS icon family in the built app, including legacy PNG pixels."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('app', type=Path)
parser.add_argument('output', type=Path)
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
info = plistlib.loads((args.app / 'Info.plist').read_bytes())
name = json.loads((root / 'project.yml').read_text())['targets']['TVBox-iOS']['settings']['base']['ASSETCATALOG_COMPILER_APPICON_NAME']
asset = root / 'Config/iOS/Assets.xcassets' / (name + '.appiconset')
errors = []
for key in ['CFBundleIcons', 'CFBundleIcons~ipad']:
    primary = info.get(key, {}).get('CFBundlePrimaryIcon', {})
    if primary.get('CFBundleIconName') != name:
        errors.append(f'{key}: selected icon family differs from project')
    for stem in primary.get('CFBundleIconFiles', []):
        if not list(args.app.glob(stem + '*.png')):
            errors.append(f'{key}: missing legacy icon {stem}')

swift = r'''
import Foundation
import CoreGraphics
import ImageIO
func pixels(_ path: String) throws -> (Int, Int, [UInt8]) {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw NSError(domain: "icon", code: 1) }
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    guard let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw NSError(domain: "icon", code: 2) }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return (image.width, image.height, bytes)
}
let a = try pixels(CommandLine.arguments[1]), b = try pixels(CommandLine.arguments[2])
guard a.0 == b.0, a.1 == b.1, a.2 == b.2 else { fatalError("Packaged icon pixels differ from selected source") }
print("PASS icon pixels \(a.0)x\(a.1)")
'''
checks = []
with tempfile.TemporaryDirectory(prefix='yingxia-icon-check-') as folder:
    folder = Path(folder)
    source = folder / 'Check.swift'
    source.write_text(swift)
    executable = folder / 'check'
    subprocess.run(['xcrun', 'swiftc', str(source), '-o', str(executable)], check=True)
    pairs = [('Icon-iphone-60@2x.png', name + '60x60@2x.png'),
             ('Icon-ipad-76@2x.png', name + '76x76@2x~ipad.png')]
    for original, packed in pairs:
        a, b = asset / original, args.app / packed
        if not a.is_file() or not b.is_file():
            errors.append(f'Missing explicit icon comparison pair: {original}, {packed}')
            continue
        decoded = folder / packed
        subprocess.run(['xcrun', 'pngcrush', '-revert-iphone-optimizations', '-q', str(b), str(decoded)], check=True)
        result = subprocess.run([str(executable), str(a), str(decoded)], capture_output=True, text=True)
        if result.returncode:
            errors.append(f'Icon pixel mismatch: {packed}')
        checks.append({'source': original, 'packaged': packed, 'pixels_match': result.returncode == 0})

# The user restored the original SF Symbols from the 20261128-163922 backup.
# Check the compiled catalog too: stale generated assets must not survive a
# cached build even after their source directories have been removed.
catalog = json.loads(subprocess.check_output(['xcrun', 'assetutil', '--info', str(args.app / 'Assets.car')], text=True))
retired_icons = sorted({entry['Name'] for entry in catalog
                        if entry.get('Name', '').startswith('Iconfont-')})
if retired_icons:
    errors.append(f'Retired iconfont resources remain in the app: {len(retired_icons)}')

report = {'asset': name, 'source_sha256': hashlib.sha256((asset / 'AppIcon.png').read_bytes()).hexdigest(),
          'legacy_icons': checks, 'errors': errors,
          'functional_icon_style': 'original SF Symbols restored from 20261128-163922 source backup',
          'retired_iconfont_assets': retired_icons,
          'validation_kind': 'bundle icon metadata and decoded pixels; no SpringBoard/device cache validation'}
args.output.mkdir(parents=True, exist_ok=True)
(args.output / 'icon-validation.json').write_text(json.dumps(report, indent=2) + '\n')
print(json.dumps(report, indent=2))
if errors:
    raise SystemExit('iOS icon validation failed')
