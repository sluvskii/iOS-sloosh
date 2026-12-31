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


def inspect_app(plist, entries):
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
    require(any(stack.get('Name') == PRIMARY for stack in stacks),
            f'assetutil could not establish a native IconImageStack for {PRIMARY}; a flat PNG icon is not sufficient')
    names = {row.get('Name') for row in rows}
    require(PREVIEWS <= names, f'Settings icon previews missing from Assets.car: {PREVIEWS - names}')
    print(f'PASS native IconImageStack for {PRIMARY}; {len(ALTERNATES)} alternate icon IDs and all {len(PREVIEWS)} previews preserved')


def verify_app(app):
    with (app / 'Info.plist').open('rb') as file:
        plist = plistlib.load(file)
    require(not (app / PACKAGE).exists() and not (app / 'icon.json').exists(),
            'Icon Composer source was copied into app instead of being compiled')
    # This runs against the actual unsigned app before IPA/release/AltStore steps.
    # On a host unable to decode the new asset schema, fail closed with diagnostics.
    command = ['xcrun', 'assetutil', '--info', str(app / 'Assets.car')]
    entries = json.loads(subprocess.check_output(command))
    require(isinstance(entries, list), 'Unexpected assetutil output')
    inspect_app(plist, entries)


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
