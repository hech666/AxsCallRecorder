#!/usr/bin/env python3
import runpy, sys
from pathlib import Path
ns = runpy.run_path(str(Path(__file__).with_name('verify-ci.py')))
ns['realtime_check']()
if len(sys.argv) > 1:
    ns['package_check'](sys.argv[1])
