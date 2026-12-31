#!/bin/zsh
# Double-click to start Read Aloud. Close this window to quit.
cd "$(dirname "$0")"
exec python3 server.py
