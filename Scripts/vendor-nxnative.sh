#!/usr/bin/env bash
# Put the complete nxnative tree at one revision into Vendor/NxNative.
#
# The snapshot is about a gigabyte, most of it the profiles' shader tables, so it is not
# committed: the revision is pinned in Vendor/NXNNATIVE_REVISION and this script materialises
# that exact tree. A local clone is used when there is one (`git archive`, so only tracked
# files arrive); otherwise the tarball is fetched from GitHub at the same revision.
#
# Usage: Scripts/vendor-nxnative.sh [clone] [revision]
#   clone     a local nxnative checkout (default: ../_research-nxnative, else GitHub)
#   revision  a branch, tag or SHA (default: the clone's HEAD, else the pin)
set -euo pipefail

cd "$(dirname "$0")/.."
dest="Vendor/NxNative"
clone="${1:-../_research-nxnative}"
pin="$(cat Vendor/NXNNATIVE_REVISION)"

if [ -d "$clone/.git" ]; then
  rev="${2:-$(git -C "$clone" rev-parse HEAD)}"
  git -C "$clone" cat-file -e "$rev^{commit}" 2>/dev/null || {
    echo "vendor-nxnative: $clone has no commit $rev" >&2
    exit 1
  }
  mkdir -p "$dest"
  git -C "$clone" archive --format=tar "$rev" | tar -xf - -C "$dest"
  files=$(git -C "$clone" ls-tree -r --name-only "$rev" | wc -l | tr -d ' ')
else
  rev="${2:-$pin}"
  mkdir -p "$dest"
  curl -fsSL "https://codeload.github.com/seedds/nxnative/tar.gz/$rev" |
    tar -xz -C "$dest" --strip-components=1
  files=$(find "$dest" -type f | wc -l | tr -d ' ')
fi

echo "$rev" > "$dest/REVISION"
python3 Scripts/patch-nxnative-x18.py "$dest/dm/tools/patch_nso.py" --revision "$rev"
echo "vendor-nxnative: $rev, $files files, into $dest"
