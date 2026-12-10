#!/usr/bin/env python3
"""Expand the app's Metal includes for makeLibrary(source:) on a CLT-only Mac."""
import re
import subprocess
from pathlib import Path

root = Path(__file__).resolve().parents[1]
sdk = Path(subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip())
headers = sdk / 'System/Library/Frameworks/RealityKit.framework/Headers'
seen = set()


def expand(path):
    if path in seen:
        return ''
    seen.add(path)
    return re.sub(r'^#(?:import|include) [<"](RealityKit/)?(\w+\.(?:h|metal))[>"]',
                  lambda m: expand((headers if m[1] else root / 'Vendor/VRMKit') / m[2]),
                  path.read_text(), flags=re.MULTILINE)


print(expand(root / 'Resources/Shaders/AvatarShadow.metal'))
print(expand(root / 'Resources/Shaders/AvatarOcclusion.metal'))
