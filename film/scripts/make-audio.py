#!/usr/bin/env python3
"""Convenience launcher. Audio synthesis itself is dependency-free Node.
No pip packages, network or external audio samples are required.
"""
from pathlib import Path
import subprocess
raise SystemExit(subprocess.call(['node',str(Path(__file__).with_suffix('.mjs'))]))
