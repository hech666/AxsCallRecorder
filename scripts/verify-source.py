#!/usr/bin/env python3
import runpy
from pathlib import Path
ns = runpy.run_path(str(Path(__file__).with_name('verify-ci.py')))
ns['source_check']()
ns['realtime_check']()
