#!/usr/bin/env python3
"""Verify native winter icon integration without trusting flattened PNG fallbacks.

XcodeGen 2.42 needs a file-type override for .icon packages. Match Apple's
Xcode 26 alternate app icons sample (`folder.iconcomposer.icon`). Newer
XcodeGen versions may infer `wrapper.icon`; normalize the one primary reference.
"""
import argparse
from collections import Counter
import json
from pathlib import Path
import plistlib
import re
import subprocess
import struct
import sys

PRIMARY = 'AppIcon-Winter'
PACKAGE = f'{PRIMARY}.icon'
ALTERNATES = {'AppIcon', 'AppIcon-Cyrillic', 'AppIcon-Glyph', 'AppIcon-Cinema'}
PREVIEWS = {f'AppIconPreview-{name}' for name in ('Default', 'Classic', 'Cyrillic', 'Glyph', 'Cinema')}
FILE_TYPE = 'folder.iconcomposer.icon'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def inspect_project(project, *, correct_type=False):
    objects = project['objects']
    refs = [key for key, obj in objects.items()
            if obj.get('isa') == 'PBXFileReference' and Path(obj.get('path', '')).name == PACKAGE]
    require(len(refs) == 1, f'Expected one native {PACKAGE} file reference, got {refs}')
    ref = refs[0]
    if correct_type:
        require(objects[ref].get('lastKnownFileType') == FILE_TYPE and
                'explicitFileType' not in objects[ref], 'Incorrect Icon Composer reference type')
    targets = [obj for obj in objects.values() if obj.get('isa') == 'PBXNativeTarget'
               and obj.get('name') == 'sloosh' and obj.get('productType') == 'com.apple.product-type.application']
    require(len(targets) == 1, 'Expected exactly one sloosh application target')
    target = targets[0]
    files = [file for phase in target['buildPhases']
             if objects[phase].get('isa') == 'PBXResourcesBuildPhase' for file in objects[phase]['files']]
    matches = [file for file in files if objects[file].get('fileRef') == ref]
    require(len(matches) == 1, f'{PACKAGE} must appear once in the app Resources build phase')
    # XcodeGen before the package override accidentally walks into .icon and adds
    # its icon.json and Assets as standalone files; that is not native compilation.
    nested = [obj.get('path') for obj in objects.values()
              if obj.get('isa') == 'PBXFileReference' and
              (f'{PACKAGE}/' in obj.get('path', '') or Path(obj.get('path', '')).name == 'icon.json')]
    require(not nested, f'Unexpected flattened Icon Composer resources: {nested}')
    configs = objects[target['buildConfigurationList']]['buildConfigurations']
    require(bool(configs), 'Missing target configurations')
    for config in configs:
        settings = objects[config]['buildSettings']
        require(settings.get('ASSETCATALOG_COMPILER_APPICON_NAME') == PRIMARY,
                'Primary app icon ID changed')
        alternates = settings.get('ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES', [])
        if isinstance(alternates, str):
            alternates = alternates.split()
        require(set(alternates) == ALTERNATES, 'Alternate icon IDs changed')
    return ref


def read_pbxproj(path):
    # Apple's plutil reads the OpenStep property-list format used by .pbxproj.
    data = subprocess.check_output(['/usr/bin/plutil', '-convert', 'xml1', '-o', '-', str(path)])
    return plistlib.loads(data)


def normalize_reference(source, ref):
    # Only update the exact PBXFileReference object identified above. Leave all
    # other file references, resource memberships, and project settings alone.
    match = re.compile(r'^([ \t]*' + re.escape(ref) + r'\b[^\n]*?=\s*\{isa\s*=\s*PBXFileReference;)([^\n]*?)(\};[ \t]*)$', re.M)
    def replace(item):
        fields = re.sub(r'\b(?:lastKnownFileType|explicitFileType)\s*=\s*[^;]+;[ \t]*', '', item[2])
        return f'{item[1]} lastKnownFileType = {FILE_TYPE}; {fields.strip()} {item[3]}'
    normalized, count = match.subn(replace, source)
    require(count == 1, f'Could not normalize exactly one Icon Composer file reference: {count}')
    return normalized


def configure_project(path):
    project = read_pbxproj(path)
    ref = inspect_project(project)
    obj = project['objects'][ref]
    if obj.get('lastKnownFileType') != FILE_TYPE or 'explicitFileType' in obj:
        source = path.read_text(encoding='utf-8')
        path.write_text(normalize_reference(source, ref), encoding='utf-8')
    inspect_project(read_pbxproj(path), correct_type=True)
    print(f'PASS {PACKAGE} is a single Icon Composer reference in sloosh Resources')


# macOS 15's assetutil uses the host's older CoreUI. It calls new native
# icon-stack records Unknown and may print a kCSIElementSignature diagnostic.
# For that exact case, read the *compiled* CAR's indexed rendition records,
# not arbitrary strings anywhere in the file. The BOM container and the
# 184-byte CSI header are described by the primary CAR format research at
# https://blog.timac.org/2018/1018-reverse-engineering-the-car-file-format/
# and the BOM table/tree layout in https://github.com/devcxm/carfile-go/blob/main/bom.go.
# No rendering or private framework invocation is needed; we only verify that
# icon stacks, rather than solely the PNG fallback, are present.
def compiled_stack_records(car):
    require(len(car) >= 32 and car[:8] == b'BOMStore', 'Invalid compiled CAR header')
    version, _, index_at, index_size, vars_at, vars_size = struct.unpack_from('>6I', car, 8)
    require(version == 1, f'Unsupported BOMStore version {version}')

    def bounded(at, size):
        require(at <= len(car) and size <= len(car) - at, 'CAR block exceeds file bounds')
        return car[at:at + size]

    index = bounded(index_at, index_size)
    require(len(index) >= 4, 'Truncated CAR block index')
    block_count = struct.unpack_from('>I', index)[0]
    require(block_count > 1 and block_count <= (len(index) - 4) // 8, 'Invalid CAR block index count')

    def block(number):
        require(0 < number < block_count, 'Invalid CAR block reference')
        at, size = struct.unpack_from('>II', index, 4 + 8 * number)
        require(at >= 32 and size > 0, 'Empty or invalid CAR block')
        return bounded(at, size)

    variables = bounded(vars_at, vars_size)
    require(len(variables) >= 4, 'Truncated CAR variable table')
    count = struct.unpack_from('>I', variables)[0]
    require(count <= (len(variables) - 4) // 5, 'Invalid CAR variable count')
    tree_refs = []
    at = 4
    for _ in range(count):
        require(at + 5 <= len(variables), 'Truncated CAR variable')
        ref, name_len = struct.unpack_from('>IB', variables, at)
        at += 5
        require(at + name_len <= len(variables), 'Truncated CAR variable name')
        if variables[at:at + name_len] == b'RENDITIONS':
            tree_refs.append(ref)
        at += name_len
    require(len(tree_refs) == 1, 'Expected one CAR RENDITIONS tree')
    header = block(tree_refs[0])
    require(len(header) >= 21 and header[:8] == b'tree\0\0\0\1' and not header[20] & 4,
            'Unsupported CAR rendition tree format')
    node, _, expected_count = struct.unpack_from('>III', header, 8)

    def read_node(number):
        data = block(number)
        require(len(data) >= 12, 'Truncated CAR tree node')
        leaf, items, next_node, _ = struct.unpack_from('>HHII', data)
        require(leaf in (0, 1) and items <= (len(data) - 12) // 8, 'Malformed CAR tree node')
        pairs = tuple(struct.unpack_from('>II', data, 12 + 8 * i) for i in range(items))
        return leaf, next_node, pairs

    # Descend the left-most branch then traverse the linked leaves.
    ancestry = set()
    while True:
        require(node not in ancestry, 'CAR rendition tree branch cycle')
        ancestry.add(node)
        leaf, _, pairs = read_node(node)
        if leaf:
            break
        require(bool(pairs), 'Empty CAR rendition tree branch')
        node = pairs[0][0]

    records = []
    visited = set()
    seen_entries = set()
    total = 0
    while node:
        require(node not in visited, 'CAR rendition leaf cycle')
        visited.add(node)
        leaf, node, pairs = read_node(node)
        require(bool(leaf), 'CAR rendition leaf chain contains a branch')
        total += len(pairs)
        for value_id, key_id in pairs:
            value = block(value_id)
            if len(value) < 184 or value[:4] != b'ISTC':
                continue
            if value[40:168].split(b'\0', 1)[0] != f'{PRIMARY}.iconstack'.encode('ascii'):
                continue
            layout = struct.unpack_from('<H', value, 36)[0]
            tlv, bitmap_count = struct.unpack_from('<II', value, 168)
            # The fixed CSI prefix is followed by a variable number of lengths.
            # New non-bitmap record kinds can have no bitmap lengths at all.
            require(bitmap_count <= (len(value) - 180) // 4, 'Invalid CSI bitmap length table')
            header_size = 180 + bitmap_count * 4
            require(tlv <= len(value) - header_size, 'Truncated CSI TLV data')
            declared = sum(struct.unpack_from('<I', value, 180 + 4 * i)[0] for i in range(bitmap_count))
            payload = value[header_size + tlv:]
            # Report only type/length for the requested icon records, not raw app assets.
            print('Indexed iconstack record:', {'layout': layout, 'tlvBytes': tlv,
                  'bitmapCount': bitmap_count, 'payloadBytes': len(payload),
                  'declaredBytes': declared, 'tag': payload[:4].hex()})
            require(layout >= 1000 and layout not in (1000, 1001, 1003, 1004, 1009, 1010),
                    'Iconstack-named CSI record is an ordinary data/image/link/color rendition')
            require(len(payload) >= 4 and declared <= len(payload) and any(payload),
                    'Iconstack CSI rendition has missing or truncated payload')
            require(not payload.startswith((b'CELM', b'MLEC', b'\x89PNG', b'\xff\xd8\xff')),
                    'Iconstack CSI rendition contains a flat raster payload')
            require(key_id not in seen_entries, 'Duplicate CAR iconstack rendition key')
            seen_entries.add(key_id)
            records.append((value_id, block(key_id)))
    require(not expected_count or total == expected_count, 'Incomplete CAR rendition tree')
    # Distinct rendition keys identify appearances; actool may deduplicate identical
    # payload blocks across appearances, so do not insist on unique value IDs.
    require(len({key for _, key in records}) >= 3,
            'Expected at least three distinct compiled AppIcon-Winter.iconstack renditions')
    return len(records)


def verify_stack_evidence(rows, stderr, car):
    if any(row.get('AssetType') == 'IconImageStack' and row.get('Name') == PRIMARY for row in rows):
        return 'assetutil IconImageStack'
    # The legacy-reader path is intentionally strict: account for the exact
    # Xcode 26 / macOS 15 diagnostic observed from the actual compiled catalog
    # and independently verify genuine records in its RENDITIONS tree. Unknown
    # assets, loose name strings, PNG variants, or source .icon alone cannot pass.
    unknown = [row for row in rows if row.get('AssetType') == 'Unknown']
    print('Legacy reader unknown icon metadata:', [
        {key: row.get(key) for key in ('Name', 'RenditionName', 'SizeOnDisk')}
        for row in unknown][:20])
    marker = f"Expecting a kCSIElementSignature but didn't find it: '{PRIMARY}.iconstack'"
    hits = stderr.count(marker)
    require(hits >= 3 and len(unknown) >= 3 and car is not None,
            'assetutil could not establish a native winter icon stack (no recognized legacy-reader evidence)')
    count = compiled_stack_records(car)
    return f'indexed native iconstack renditions ({count}) + legacy CoreUI diagnostics ({hits})'


def inspect_app(plist, entries, *, stderr="", car=None):
    icons = plist.get('CFBundleIcons', {})
    primary = icons.get('CFBundlePrimaryIcon', {})
    # Keep the canonical primary name; never allow a successful compile to
    # silently switch back to the undecorated AppIcon set.
    require(primary.get('CFBundleIconName') == PRIMARY,
            f'Unexpected primary icon in compiled Info.plist: {primary}')
    require(set(icons.get('CFBundleAlternateIcons', {})) == ALTERNATES,
            f'Unexpected alternate icons: {list(icons.get("CFBundleAlternateIcons", {}))}')
    rows = [entry for entry in entries if isinstance(entry, dict)]
    stacks = [row for row in rows if row.get('AssetType') == 'IconImageStack']
    summary = Counter(row.get('AssetType', 'metadata') for row in rows)
    print('Compiled asset types:', dict(sorted(summary.items())))
    print('Compiled icon stacks:', [stack.get('Name') for stack in stacks])
    evidence = verify_stack_evidence(rows, stderr, car)
    names = {row.get('Name') for row in rows}
    require(PREVIEWS <= names, f'Settings icon previews missing from Assets.car: {PREVIEWS - names}')
    print(f'PASS native icon stack for {PRIMARY} ({evidence}); {len(ALTERNATES)} alternate icon IDs and all {len(PREVIEWS)} previews preserved')


def verify_app(app):
    with (app / 'Info.plist').open('rb') as file:
        plist = plistlib.load(file)
    require(not (app / PACKAGE).exists() and not (app / 'icon.json').exists(),
            'Icon Composer source was copied into app instead of being compiled')
    # This runs against the actual unsigned app before IPA/release/AltStore steps.
    # Legacy CoreUI may not decode the stack payload, but the independent CAR
    # rendition-tree check below can attest to its presence without rendering.
    catalog = app / 'Assets.car'
    command = ['xcrun', 'assetutil', '--info', str(catalog)]
    result = subprocess.run(command, capture_output=True, check=True)
    stderr = result.stderr.decode('utf-8', errors='replace')
    if stderr:
        print(stderr.rstrip(), file=sys.stderr)
    entries = json.loads(result.stdout)
    require(isinstance(entries, list), 'Unexpected assetutil output')
    inspect_app(plist, entries, stderr=stderr, car=catalog.read_bytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument('--configure-project', type=Path, metavar='PBXPROJ')
    modes.add_argument('--verify-app', type=Path, metavar='APP')
    args = parser.parse_args()
    if args.configure_project:
        configure_project(args.configure_project)
    else:
        verify_app(args.verify_app)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
        print(f'::error title=Native Icon Validation::{error}', file=sys.stderr)
        sys.exit(1)
