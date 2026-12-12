#!/usr/bin/env python3
"""Visible Xcode naming contract; immutable settings are compared by digest."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
OMIT = {'PRODUCT_NAME', 'PRODUCT_MODULE_NAME', 'TEST_HOST', 'TEST_TARGET_NAME'}

def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode()).hexdigest()

def protected_settings(settings):
    return {k: v for k, v in settings.items() if k not in OMIT}

def check():
    baseline = json.loads((ROOT / 'scripts/xcode-naming-baseline.json').read_text())
    project = ROOT / 'Stillmint.xcodeproj'
    assert project.is_dir(), 'Expected Stillmint.xcodeproj (visible project rename not implemented)'
    objects = json.loads(subprocess.check_output(['plutil', '-convert', 'json', '-o', '-', str(project / 'project.pbxproj')]))['objects']
    assert sorted(objects) == baseline['uuids'], 'PBX UUID set changed'
    for uuid, expected in baseline['settings'].items():
        assert digest(protected_settings(objects[uuid]['buildSettings'])) == expected, f'Protected identity/signing/version/settings drift: {uuid}'
    for uuid, old in baseline['targets'].items():
        target = objects[uuid]
        new = old.replace('ClearKeep', 'Stillmint', 1)
        assert target['name'] == new and target['productName'] == new, f'Target/product must be {new}'
        product = objects[target['productReference']]['path']
        assert product == new + ('.app' if old in ('ClearKeep', 'ClearKeepStoreKitHost') else '.xctest'), f'Wrong product: {product}'
        for config in objects[target['buildConfigurationList']]['buildConfigurations']:
            settings = objects[config]['buildSettings']
            assert settings.get('PRODUCT_MODULE_NAME') == old, f'Compatibility module must stay {old}'
            if old in ('ClearKeepTests', 'ClearKeepStoreKitTests'):
                host = 'Stillmint' if old == 'ClearKeepTests' else 'StillmintStoreKitHost'
                assert settings['TEST_HOST'] == f'$(BUILT_PRODUCTS_DIR)/{host}.app/{host}'
            if old == 'ClearKeepUITests':
                assert settings['TEST_TARGET_NAME'] == 'Stillmint'
    for name in ('Stillmint', 'StillmintE2E', 'StillmintStoreKit'):
        tree = ET.parse(project / 'xcshareddata/xcschemes' / (name + '.xcscheme'))
        for ref in tree.iter('BuildableReference'):
            assert ref.get('ReferencedContainer') == 'container:Stillmint.xcodeproj'
            assert ref.get('BlueprintName', '').startswith('Stillmint')
            assert ref.get('BuildableName', '').startswith('Stillmint')
        for ref in tree.iter('TestPlanReference'):
            assert 'ClearKeep' not in ref.get('reference', '')
        archive = tree.find('ArchiveAction')
        assert archive is not None and archive.get('buildConfiguration') == 'Release'
    for name in ('StillmintE2E', 'StillmintStoreKit'):
        plan = (ROOT / (name + '.xctestplan')).read_text()
        assert 'container:ClearKeep.xcodeproj' not in plan and 'container:Stillmint.xcodeproj' in plan
    for name in ('run-unit.sh', 'run-e2e.sh', 'run-storekit.sh'):
        source = (ROOT / 'scripts' / name).read_text()
        assert 'ClearKeep.xcodeproj' not in source and 'Stillmint.xcodeproj' in source
    for name, expected in baseline['business'].items():
        assert hashlib.sha256((ROOT / name).read_bytes()).hexdigest() == expected, f'Business source changed: {name}'

if __name__ == '__main__':
    try:
        check()
    except (AssertionError, KeyError, OSError) as error:
        print('FAIL:', error)
        sys.exit(1)
    print('PASS: visible project/product/schemes, compatibility modules, hosts and immutable identity baseline')
