#!/usr/bin/env python3
"""Download the native build artifacts of the latest willfaust/Madeira CI run.

The fork only changes app source. Upstream's Xcode 27 workflow already builds the
expensive native inputs (LLVM, FEX, the 32-bit Windows DLLs and the runtime
components); its artifacts are public and stay available for a day. Reusing them
lets the fork build its IPA without recompiling LLVM and FEX.

Usage: fork-fetch-upstream-artifacts.py <sdk-key>
Exit status 1 when no matching upstream run/artifact set exists.
"""
from pathlib import Path
import json
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
UPSTREAM = 'willfaust/Madeira'
WORKFLOW = 'build.yml'
# dock is built locally by build-ipa.sh because the fork carries dock-patches
RUNTIME = ['windows', 'moltenvk', 'zink', 'mesa-d3d12', 'vulkan-pe', 'kosmickrisp']


def gh_json(*args):
    out = subprocess.check_output(['gh', 'api', *args], text=True)
    return json.loads(out)


def gh_download(endpoint, dest):
    with open(dest, 'wb') as f:
        subprocess.run(['gh', 'api', endpoint], stdout=f, check=True)


def extract(archive, dest):
    dest.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive) as z:
        z.extractall(dest)


def main():
    if len(sys.argv) != 2:
        sys.exit('usage: fork-fetch-upstream-artifacts.py <sdk-key>')
    sdk = sys.argv[1]
    runs = gh_json(f'repos/{UPSTREAM}/actions/workflows/{WORKFLOW}/runs?per_page=20')['workflow_runs']
    runs.sort(key=lambda r: r['created_at'], reverse=True)
    for run in runs:
        if run.get('head_branch') != 'main':
            continue
        try:
            arts = gh_json(f'repos/{UPSTREAM}/actions/runs/{run["id"]}/artifacts?per_page=100')['artifacts']
        except subprocess.CalledProcessError:
            continue
        by_name = {a['name']: a for a in arts if not a.get('expired')}
        wanted = {
            f'native-llvm-{sdk}': ROOT / 'toolchains',
            f'native-fex-{sdk}': ROOT / 'FEX' / 'build-ios',
            f'native-i386-{sdk}': ROOT / 'app' / 'Madeira' / 'i386-windows',
        }
        for name in RUNTIME:
            wanted[f'runtime-{name}'] = ROOT / '.runtime-cache'
        if not all(n in by_name for n in wanted):
            continue
        print(f'Using upstream run {run["id"]} ({run["head_sha"][:12]}, {run["created_at"]})')
        with tempfile.TemporaryDirectory(prefix='madeira-upstream-') as tmp:
            for name, dest in wanted.items():
                art = by_name[name]
                archive = Path(tmp) / f'{name}.zip'
                gh_download(f'repos/{UPSTREAM}/actions/artifacts/{art["id"]}/zip', archive)
                extract(archive, dest)
                print(f'  {name} -> {dest.relative_to(ROOT)}')
        # The upstream artifacts are extracted in the layout the build scripts expect.
        # Confirm the two checks build-llvm-ios.sh and runtime-components.py make.
        llvm = ROOT / 'toolchains' / 'llvm-ios-build'
        if not (llvm / '.madeira-cache.sha256').is_file():
            sys.exit('upstream LLVM artifact lacks .madeira-cache.sha256')
        subprocess.run(['sh', '-c', 'cd "$1" && shasum -a 256 -c .madeira-cache.sha256 >/dev/null', 'sh', str(llvm)], check=True)
        import os
        env = dict(os.environ, MADEIRA_RUNTIME_SDK=sdk)
        for name in RUNTIME:
            subprocess.run([sys.executable, str(ROOT / 'tools/build/runtime-components.py'), 'stage', name],
                           cwd=ROOT, env=env, check=True)
        return 0
    sys.exit(f'no upstream {WORKFLOW} run has the complete artifact set for SDK key {sdk}')


if __name__ == '__main__':
    sys.exit(main())
