#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"
ARCHIVE="submission.zip"
rm -f "$ARCHIVE"
zip -r "$ARCHIVE" vcs.sh test.sh package.sh Makefile >/dev/null
printf 'Created %s\n' "$ARCHIVE"
