# SwitchForge — complete handover brief for an assistant taking over

Written 2026-11-17. Repository `shplash/SwitchForge`, branch `main`, HEAD `52af8a2`
("Check for the IPA the build writes"). Working tree clean, everything pushed.

This document is written for another AI assistant with no access to the previous
conversation. It records what the product must be, what is built and proven, what is not,
and exactly what to do next. Do not trust anything here as "it works" unless a section
says how it was measured.

---

## 1. What the product is

An iPhone app that takes a Nintendo Switch game dump (`.nsp`, `.xci`, `.nsz`, `.xcz`,
`.nup`) and produces an installable IPA **on the phone itself**. No Mac, no PC, no build
server, no cloud conversion, no upload of the user's game or keys.

Four hard constraints follow from that, and every design decision comes from them:

1. **The app cannot `exec` anything.** A binary shipped inside an iOS app is bytes, not a
   tool. So no external converter, no Ryujinx process, no `.NET` tool.
2. **The app cannot link or compile native code at run time.** iOS has no compiler on
   device. Therefore the game's code has to be *written into an executable that was
   already linked and signed*, by the app, at build time on the phone.
3. **Game data must not go into the IPA.** A 15 GB game inside an `.ipa` cannot be
   installed (iOS refuses, `PackageExtractionFailed`), and it would turn the user's game
   into a file that is trivial to pass on. The game data is a separate image written by
   the app and read by the host at run time.
4. **Apple allows exactly one executable segment.** ITMS-90999 / `loader.c` states it. Any
   design that appends a second `__TEXT`-like segment is refused by `codesign` and by iOS.

The last point is why the project reserves a section **inside `__TEXT` at link time**
(`ExecutableReservation.c`, a 32 MiB `const unsigned char` in `__TEXT,__dmcode`) and writes
the game's code into it afterwards. That is the load-bearing design decision of the whole
project.

---

## 2. What it does today, end to end

Ten stages, run in order on the phone. A stage that returns `.blocked` stops the run; a
stage that returns `.skipped` does not.

| # | Stage | What it does |
|---|---|---|
| 1 | Read game files | Parses PFS0 (`nsp`), XCI, NSZ/XCZ, NUP; lists NCAs |
| 2 | Check keys | Reads `prod.keys`, decrypts every NCA header with `header_key`, names (never logs) the keys each section needs |
| 3 | Extract game modules | Decrypts the Program NCA's ExeFS (AES-CTR), verifies the section's hash table and every 0x8000 block, writes the 6 ExeFS files |
| 4 | Extract game data | Decrypts the RomFS section, verifies all 6 IVFC levels and every block, parses NCA RomFS metadata, writes every file, reads each back |
| 5 | Write the game-data image | Packs the extraction into one `DMROMFS1` image (header, file bytes, 24-byte index entries, name pool), verifies every file's SHA-256 against the image |
| 6 | Rewrite game modules | Parses each NSO, applies Apple-vs-Horizon instruction rewrites (exclusive access acquire/release ordering, etc.), writes `<name>.patched.bin` + `<name>.fixups.tsv` |
| 7 | Split (and translate) shaders | Finds shader programs in ExeFS/RomFS: GLSLC outputs, BNSH archives, bare control sections; opens Unity bundles and uncompressed Unreal paks; writes `BTCDBTCD` packages, `shader_map.tsv`, `shader_facts.tsv`; reads them back. **The translation to Metal is not built.** |
| 8 | Compile Metal libraries | Self-test: compiles an MSL source with `MTLDevice.makeLibrary(source:)` and builds a pipeline. Proves Metal compiling works on the device. |
| 9 | Link the host executable | Plans each module into pieces (`__dm<name>x0`, `__DM<name>W,__img`, `__dm<name>x1`), writes them into the template's `__TEXT,__dmcode`, removes the stale signature, asserts exactly one executable segment |
| 10 | Package the IPA | Builds `Payload/<Game>.app`: linked executable, rewritten `Info.plist`, the whole app's other files, `romfs.id`; zips it, reads it back |

### Evidence, by stage (device = iPhone16,1, iOS 27.0.1, Balatro `0100CD801CE5E000 v0`, 87 MB NSP)

- Stages 1–5: **device- and dump-proven** (build 70 on *The King is Watching*, builds 145/148/151 on Balatro). Balatro: 798 ExeFS blocks verified, 6 files written and read back; 3,687 IVFC blocks verified; 200 RomFS files written and read back; a 60,191,636-byte image written and every file's SHA-256 matched.
- Stage 6: runs on device, output not otherwise checked (1,716 instructions changed on Balatro).
- Stage 7: runs and correctly finds **0 shaders** in Balatro (it is a LÖVE/Lua game; its RomFS is 200 `.lua` files). Never found a shader in a game that has them, and never translated one.
- Stage 8: proven on device (3 functions in 7.7 ms).
- Stage 9: **proven on a device** since build 151 — 19,375,422 bytes written into `__TEXT,__dmcode` at file offset 1,114,112, 5 segments, exactly one (`__TEXT`) executable, stale signature removed.
- Stage 10: **proven on a device** since build 151 — `Balatro.ipa`, 7.6 MB compressed, every entry read back.

The IPA installs. **It does not run the game**, because there is no host.

---

## 3. Why it does not run the game yet (the whole remaining problem)

A Switch game does not talk to iOS. It calls into **Horizon** — Nintendo's OS — through
services and `svc` instructions, and it draws through **NVN**, Nintendo's GPU API. iOS has
neither. Something must stand in for both, inside the app, and run the game's own ARM64
code natively (the iPhone is ARM64, so no CPU emulation is needed).

That "something" is called the host in this project. It exists in a sister project,
`nxnative` (MIT), vendored into this repo under `Host/`:

| Path | What it is | Size |
|---|---|---|
| `Host/host/` | Horizon stand-in: `loader.c` (maps the game's sections), `hle_svc.c` (syscalls), `hle_thread.c`, `hle_fs.c`, `hle_hid.c`, `hle_audio.c`, `hle_audren.c`, `hle_codec*.c`, `hle_oe.c`, `hle_cheat*.c`, `hle_fs.c`, pads, haptics, web, save sync, `romfs_image.h` | ~84 files |
| `Host/gfx/nvn/` | NVN rebuilt on Metal: `nvn_mtl.m` (17,231 lines), `nvn_thunks.S` (16,360 lines), `hle_nvn.c`, `nvn_tex.c`, `nvn_owner.m`, `nvn_refl.m`, `include/nvn.h` | 46 files |
| `Host/gfx/msl/` | 14 Metal shaders the replay layer uses (clear, present, deswizzle, geometry, ixc, mdx, tf, wide…) | 14 files |
| `Host/gfx/tex/` | Texture decode / format conversion (`nvn_deswizzle`, `nvn_fmt_mtl`) | 8 files |
| `Host/ios/Sources/` | Upstream's app shell: `main.m`, `front_ios.m`, `DmGamepad.m`, `CloudSaves.m`, `SaveSync.m`, launcher Swift | 18 files |
| `Host/ios/tools/` | Upstream's build generators: `gen_build.py`, `gen_embed.py`, `gen_resources.py`, `ios_metal.py`, `stage_resources.sh`, `pack_ipa.py`, `xcode_projects.py` | 10 files |

**~89,500 lines. None of it is compiled by this project's Xcode target.** `project.yml`
does not reference `Host/`. Vendored is not built. Nothing in that tree has ever been
compiled in this repository.

---

## 4. How upstream builds that host (the recipe to port)

From `_research-nxnative/dm/ios/project.yml`, `dm/host/Makefile` and `dm/ios/tools/*`:

- **The source set is generated.** `gen_build.py` reads the compile commands in
  `dm/host/Makefile` and writes `Gen/src/*.c` plus `Gen/dm.xcconfig` (header search paths,
  frameworks). The Xcode target compiles `Gen/src`, not `dm/host`.
- **The game is embedded as assembly.** `gen_embed.py` converts the rewritten modules and
  their `*.fixups.tsv` into `Gen/embed.S`, compiled into the app. That is upstream's answer
  to "cannot link on device".
- **Per-game resources are copied in.** `Gen/dm` holds the fixups tables, `shader_map.tsv`,
  `c1` list, warm-up list; `stage_resources.sh` copies them plus the game's files.
- **Metal shaders are compiled at build time** by `ios_metal.py` running Xcode's Metal
  compiler over `dm/gfx/msl/*.metal`; the result is loaded as a `.metallib`.
- **Target settings that are not defaults:**
  - `IPHONEOS_DEPLOYMENT_TARGET = 26.0` (the replay layer uses Metal 4, `MTL4CommandQueue`)
  - `OTHER_CFLAGS = -mcpu=apple-m1` (the host's assembly uses LSE atomics the default
    baseline rejects; `-mcpu=apple-m18` in the AV1 decoder caused SIGILL on an M1 iPad)
  - `CLANG_ENABLE_OBJC_ARC = YES`
  - `GCC_C_LANGUAGE_STANDARD = gnu11`
  - `GCC_WARN_INHIBIT_ALL_WARNINGS = YES`
  - `DmIOS-Bridging-Header.h` for the Objective-C bits the Swift shell calls
- Upstream then builds a **fresh Xcode project per game** on a Mac.

## 5. What makes SwitchForge different from upstream, and why the port is not a copy

Upstream generates an `embed.S` per game. SwitchForge instead writes into
`__TEXT,__dmcode`, a section reserved at link time, so the host binary is built **once** by
CI and the game's code is placed into it on the phone. Consequences for the port:

1. `Gen/embed.S` is **not needed**. The host must find the game's sections with
   `getsectiondata("__TEXT", "__dm<name>x0" / "x1")` and `__DM<name>W,__img` — the same
   names `loader.c` already looks up — instead of from symbols a generator emitted.
2. The per-game tables (`shader_map.tsv`, shader packages) are already produced by stages 7
   and 10, and `HostBundle` in Swift names the paths upstream reads.
3. The game-data image is written by stage 5 as `GameData/RomFS.img` and must reach
   `Documents/romfs.img`, because that is what the host's `romfs_locate` reads. Today it
   lands in `GameData/`, which the host does not look in. **This is a known, unfixed gap.**
4. Deployment target must rise from iOS 16 to iOS 26 for the host's Metal 4 usage.

## 6. The ordered plan (each step is a CI experiment, in this order)

1. **Compile `Host/host` for `iphoneos` as a static library, alone.** Generate `Gen/src`
   from `Host/host/Makefile`, compile with the five settings above. Do not link it into the
   app yet. Its compiler errors are the work list: missing headers, `dm/third_party`, dav1d
   (AV1), Oodle, whatever is genuinely needed. **Nothing in this repo has ever tried this.**
2. **Compile `Host/gfx/msl/*.metal`** with `xcrun -sdk iphoneos metal` and package a
   `.metallib`.
3. **Link the host into the app target** (`project.yml`), expose one entry point
   (`dm_host_start`) through a bridging header, and call it when the app is a converted game.
4. **Replace `embed.S` with `getsectiondata`** in `loader.c`'s lookup.
5. **Ship per-game resources** where `HostBundle` says (`dm/`, `msl/`, `romfs.id`) and move
   the image to `Documents/romfs.img`.
6. **Raise the deployment target to 26.0**, add `-mcpu=apple-m1`, keep the reserved section.
7. **Run Balatro on the phone** and read the host's log (`log.txt` in Documents).

Steps 1 and 2 are CI build engineering. Step 3 is the one that turns the IPA into a game
app. Step 7 is the only step that proves any of it.

---

## 7. Facts already measured (do not re-derive, and do not contradict)

- **ExeFS/RomFS encryption rule.** AES-CTR counters are **NCA-relative**
  (`section.offset - ncaBaseOffset`), not package-absolute. A package-absolute counter
  produced "no key reproduces the master hash" on a real NSP; the arithmetic on the
  report's own numbers proved it (section offsets minus `0xB90` became contiguous and ended
  exactly at the NCA size).
- **IVFC `MaxLayers` is 7** for an NCA RomFS: the master hash plus six hashed levels. The
  six records start at `+0x10`; a seventh would begin inside the salt. `IVFC.parse`
  accepts exactly 7 and refuses 6.
- **The append route fails `codesign`.** Appending a second executable segment (`__DMPOCT`)
  failed `codesign --verify --strict` twice with two different virtual layouts. **The cause
  is unknown and must stay unknown**; the project avoids the shape instead. The in-place
  reserved section passes `codesign --verify --deep --strict`.
- **Balatro's rewritten module sizes (device, build 130):** `main` 5.4 MB, `rtld` 65 KB,
  `sdk` 14.7 MB — about 20 MB of real content. With each module's bss carried as file bytes
  it was 283 MB for `main` alone; that was what pushed the reservation from 1 MiB to 32 MiB
  and made the planner drop the bss tail.
- **IPA contents bug (build 151).** The archive held 3 files (executable, `Info.plist`,
  `romfs.id`) because the package stage's placement list held only those. Fixed: the package
  stage now walks the running bundle and carries every file except the binary, the rewritten
  `Info.plist`, the signature (`_CodeSignature`, `SC_Info`, `embedded.mobileprovision`),
  `PkgInfo`, and the game's data.
- **Mode bug (build 148).** `IPAPackager.check(executable:)` refused a file whose *source*
  execute bit was missing, although the archive's mode comes from
  `ZipWriter.Entry.file(executable: true)`. It now repairs the bit instead of stopping.
- **Stage 7 used to return `.blocked`**, which ends the run, so stages 8–10 never ran and no
  game could ever produce an IPA. It now returns `.done` or `.skipped` and says the shaders
  are not translated.
- **A dylib-converting sideloader (LiveContainer or similar) installs the app as
  `MH_DYLIB`.** The pipeline recovers the template only when the file holds `LC_MAIN` and
  the `__TEXT,__dmcode` section, and reads the header field back as `MH_EXECUTE` with no
  other byte changed. On an ordinary install this code never runs.
- **CI:** two jobs — `sources` (`ubuntu-latest`, runs `Scripts/check-sources.sh`) and `build`
  (`macos-15-intel`, tests + IPA + the machotest IPA). `macos-15` (arm64) is capacity
  constrained and cancels runs; the Intel pool is deliberate. The workflow concurrency
  group is `switchforge-ipa-v7-${{ github.ref }}`; an orphaned run can hold it, and the
  escape hatch is bumping the suffix.

---

## 8. Repository map (what to read for what)

- `App/Sources/Backend/BuildPipeline.swift` (1,981 lines) — the ten stages, the log at every
  boundary, `splitStage`, `linkStage`, `packageStage`, `bundleResources(except:)`.
- `App/Sources/Backend/Package/` — `PackageScanner`, `PFS0`, `NCAHeader`, `KeySet`,
  `NCADecryptor`, `SectionReader`, `AESCTR`, `AESXTS`, `IVFC`, `RomFS`, `ExeFSExtractor`,
  `RomFSExtractor`, `ProgramTitle` (base/update/DLC decision), `NSO`, `NSORewriter`.
- `App/Sources/Backend/Archive/GameDataArchive.swift` — `DMROMFS1` writer and reader.
- `App/Sources/Backend/MachO/` — `MachO` (parse/validate, segment order), `MachOWriter`
  (write into a reserved section; `append` kept for comparison), `EmbedPlanner` (module →
  pieces), `ExecutableReservation.c` (`__TEXT,__dmcode`, 32 MiB), `MachOSelfTest`.
- `App/Sources/Backend/Shaders/` — `ShaderSplitter`, `ShaderPackage`, `ShaderLibrary`,
  `EngineArchive` (Unity bundle, uncompressed Unreal pak).
- `App/Sources/Backend/IPA/` — `IPAPackager`, `ZipWriter` (streaming zip, zip64).
- `App/Sources/Backend/Diagnostics.swift` — bounded streaming build log (4,000-line tail,
  64 MiB file, categories, never formats key bytes).
- `App/Sources/Model/AppModel.swift` — build lifecycle, cancellation
  (`CancellationToken`), diagnostics reports, `publishedIPA(for:)`.
- `App/Sources/Views/` — `LibraryView`, `NewBuildView`, `BuildsView` (output section with a
  share sheet for the IPA), `DiagnosticsView` (copy + share + problems filter),
  `SettingsView` (keys, executable self-test), `StorageView`, `RootView`.
- `App/Tests/` — 33 test files, synthetic fixtures only. Highlights:
  `HostImageCompatibilityTests` (the host's C free-image guards re-implemented in Swift),
  `CTRCounterTests`, `IVFCHeaderTests`, `MachOWriterTests`, `EmbedPlannerTests`,
  `IPAPackagingTests`, `ShaderSplitterTests`, `EngineArchiveTests`.
- `Scripts/check-sources.sh` (851 lines) — ~40 behavioural source checks used by CI. It
  asserts things like "no stage takes the first Program NCA it finds", "the app must not
  claim an IPA it did not produce", "cancelBuild does not clear runningTask". Add a check
  when a bug's cause is a shape of code.
- `docs/` — `handover.md` (900 lines, the honest running record),
  `host-port.md` (the port plan), `compatibility.md`, `executable-generation.md`,
  `stages-7-10.md`, `romfs-image-compatibility.md`, `troubleshooting.md`.
- `Host/` — the vendored host (section 3).

---

## 9. Rules this repository is worked under (from the user's `rules` repo)

- Never add comments; keep existing ones, and correct any made wrong by a change.
- Commit title only, short and plain, never a body. No signatures or tool attributions.
- Never open a PR unless asked; never merge one unless asked.
- Never bump version numbers, never publish a release; builds go to the private draft
  `builds` release.
- Never edit the README unless asked.
- Never log or print a key value or game data. Key **names** only.
- Keep changes minimal; no reformatting or renaming untouched code.
- Do not modify the sibling `ModShelf` project.
- Say plainly what could not be checked; never claim a check you did not make.

## 10. What must never be claimed without measuring it

- That `Host/` compiles. It has never been compiled here.
- That an IPA runs a game. No game has run through any host in this project.
- That shaders are translated. They are extracted only; NVN→MSL is `dmsh_xlate`, a committed
  .NET NativeAOT binary upstream, which an iOS app can neither exec nor link as-is.
- That the append-a-segment route works. It does not; the cause of the `codesign` refusal is
  unknown and must not be guessed at a third time.
- That `getsectiondata` works on a device. `SwitchForge-machotest.ipa` exists for that test
  and **has never been sideloaded**.

## 11. Current progress, honestly

- Reading, keys, ExeFS, RomFS, image, rewrite, split, Metal self-test, link, package: **100%,
  device-proven** except shader translation (not built) and host execution (not built).
- IPA contents and UI/log export: **100%**, pushed, CI green on the commit before the host
  was vendored (the host adds no compiled code, so CI is unaffected).
- Host sources vendored: **100%**.
- Host port plan: **100%** as a document.
- Host compiled and linked: **0%**.
- Playable game: **25%** — roughly "everything except the part that makes a game run".

## 12. The single next action

Add a CI job that runs step 1 of section 6 — generate `Gen/src` from
`Host/host/Makefile`, compile it for `iphoneos` with the five settings, and upload the
compiler log as an artifact. Expect failure. The errors are the port's real work list, and
they are the only reliable guide, because nothing on this device can compile anything.
