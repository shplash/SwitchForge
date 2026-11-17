# Vendored from nxnative

`NxNative/` is a complete snapshot of <https://github.com/seedds/nxnative> at the revision in
`NXNNATIVE_REVISION` — the whole tree, not a submodule and not a hand-picked selection.

**It is not committed to this repository.** The snapshot is about a gigabyte, most of it the
profiles' shader tables (`dm/games/*/shader_map.tsv`, `shader_pairs.tsv`), and pushing that
from a phone kills the app doing the pushing. What is committed is the pin above and
`Scripts/vendor-nxnative.sh`, which materialises the tree at exactly that revision:

```
Scripts/vendor-nxnative.sh                 # fetch the pinned revision from GitHub
Scripts/vendor-nxnative.sh ../_research-nxnative <sha>   # from a local clone instead
```

The tree is `.gitignore`d, so it never enters a commit by accident. Nothing in `project.yml`
compiles it: `Host/` is still what the app builds, and moving the app onto these trees is the
next step of the port (`docs/host-port.md`).
