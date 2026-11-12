# Generating the game's executable

This is the hardest part of the product and it decides the project's shape, so it
is written down separately from the stage list.

The question: **can an iPhone turn a rewritten Switch module into a valid,
installable iOS executable without a Mac, a PC or a cloud service?**

Nothing here has been run on a device. It records what the upstream source actually
does, what that forces, what has been built and proven on a Mac, and the one
experiment that settles the rest.

## What the target actually is

From upstream nxnative, read directly at the files named:

**1. `dm/ios/tools/gen_embed.py` does not link the game's code.** It emits
assembly whose only content is `.incbin` directives. Per module named `n`, with an
optional tag `t` (a program of a multi-program application):

| Section | Segment | What it holds |
|---|---|---|
| `__dm<t><n>x0` | `__TEXT` | original text: `[0, round16K(TEXT_END))` |
| `__img` | `__DM<t><n>W` | read/write: `[round16K(TEXT_END), PATCH_OFF)` |
| `__dm<t><n>x1` | `__TEXT` | patch area: `[PATCH_OFF, round16K(end of file))` |
| `__dm<t><n>x2` | `__TEXT` | optional back patch area (a text longer than `B` reaches) |

The NRO modules a game loads at run time are **packed** rather than given sections
of their own, because a Mach-O file has at most 255 sections: three per module
would exceed it for a game with 98 NROs. Their pieces follow one another in
`__TEXT,__dm<t>_nro_x0`, `__DM<t>_NRO_W,__img` and `__TEXT,__dm<t>_nro_x1`, and
`__DATA,__dm<t>_nro_tab` lists each module's name (32 bytes) and the offset and
length of its three pieces. A game whose code arrives through `nn::jit` gets the
image in `__TEXT,__dm<t>_jit`.

**2. Every piece is 16 KB aligned at both ends.** `place()` in `gen_embed.py`
emits `.p2align 14`, the `.incbin`, a `.space` fill, then `.p2align 14` again,
because `vm_remap` takes whole pages. The script also asserts that each segment
and section name is at most 16 bytes, which is the size of the field.

**3. The W segment is read/write, not executable.** `gen_embed.py` prints
`-Wl,-segprot,__DM<t><n>W,rw,rw` for the linker, and its header comment gives the
reason: only one segment may carry execute permission, because Apple's
ITMS-90999 forbids more in an App Store submission. So all the code — original
text, patch area and back patch area — must live in the executable segment
`__TEXT`, and only data lives in `__DM…W`.

**4. At run time `dm/host/loader.c` finds the pieces by name.** For a normal
module (line 762):

```c
x0 = getsectiondata(IMAGE_MH, "__TEXT", sx0, &z0);
w  = getsectiondata(IMAGE_MH, dm,       "__img", &zw);
x1 = getsectiondata(IMAGE_MH, "__TEXT", sx1, &z1);
x2 = getsectiondata(IMAGE_MH, "__TEXT", sx2, &z2);   // only when m->back_len
```

and then it checks the layout it got (line 772):

```c
if (z0 + zw != (front ? m->file_image_len : (uint64_t)m->patch_off) ||
    (z0 & 0x3FFF) || (zw & 0x3FFF) || (z1 & 0x3FFF) ||
    ((uintptr_t)x0 & 0x3FFF) || ((uintptr_t)w & 0x3FFF) || ((uintptr_t)x1 & 0x3FFF))
    die("%s embedded section layout mismatch ...", m->name);
```

So what the loader requires of the Mach-O is precise and small:

- each section is found by its exact `(segname, sectname)` pair;
- each piece's **size** is a multiple of 16 KB, and each section's **address** is
  16 KB aligned;
- `x0`'s size plus `W`'s size equals the module's `PATCH_OFF` (or, for a patch
  area before the base, its `FILE_IMAGE_LEN`);
- `x0`, `x1`, `x2` are in an executable segment, `W` in a read/write one.

It does **not** require the pieces to be adjacent to one another in the file or in
memory. `loader.c` reserves one contiguous range itself and `vm_remap`s each piece
into it at the module's original relative offsets, so the run-time layout is
byte-identical to the module image and no PC-relative reference needs fixing.

**5. `loader.c`'s own header states the constraint that makes this necessary:** on
iOS the two blocks "must be embedded as is as signed code segments". The pages are
`vm_remap`ped out of the executable's own signed mapping, so they have to be
signed, executable code in the first place.

## The three consequences

**A. No symbols cross from the game into the host.** The game's code is not
linked against anything. It arrives as opaque bytes in named sections, and the
host resolves the game's imports at run time through its own HLE tables
(`__DATA,swhle`, `__DATA,swforce`). Nothing at build time needs the game's symbol
table.

**B. The bytes must be inside a signed executable.** They are not loaded from a
file and not JIT-compiled; they are `vm_remap`ped from the executable's own
mapping, which only works if the pages are already code-signed as executable. A
dynamic-loading or "load the module from Documents" design cannot work here.

**C. A linker *is* needed — but only once, and not for the game.** The host
itself (tens of thousands of lines of C/Objective-C, plus Metal) has to be
compiled against the iOS SDK. That cannot happen on the phone.

## The decision

**Ship a prebuilt generic host template, and append the game's sections to it on
the device.**

- GitHub Actions compiles the host **once**, from SwitchForge's own vendored host
  sources, into a template executable. This is SwitchForge building its own app —
  no user game data is involved, which is the line the product requirement draws.
- On the phone, SwitchForge appends the module's pieces as Mach-O sections and
  writes the load commands that describe them. That is Mach-O rewriting in Swift:
  no compiler, no linker, no SDK.
- The result is unsigned. The user's sideloading tool signs the bundle, exactly as
  it already does for nxnative's own IPA.

Why this is sound, given the three consequences above:

- (A) means appending sections needs no symbol resolution and no relocation.
- (B) is satisfied: the appended sections are part of the signed executable.
- (C) is satisfied once, in CI, on SwitchForge's own code.

## The structural problem this has to solve

An earlier version of this document said the device would append "one new
`LC_SEGMENT_64` containing `__dm<name>x0` / `__DM<name>W,__img` /
`__dm<name>x1`". **That was wrong.** A Mach-O section's `segname` must equal the
name of the segment that contains it, so:

- `x0`, `x1` and `x2` belong to the **existing `__TEXT` segment**. Appending them
  means adding three `section_64` records to `__TEXT`'s command, growing its
  `nsects`, and growing `__TEXT`'s `filesize` and `vmsize` to cover them.
- `__img` belongs to a **new segment named `__DM<name>W`**, with its own
  `LC_SEGMENT_64`, `initprot`/`maxprot` of `rw` and one section `__img`.

`__TEXT`'s file range is `[0, filesize)`, and everything else in the file — every
other segment, and `__LINKEDIT` — follows it. Extending `__TEXT` past the current
end of file would overlap them, which is not a valid Mach-O. So appending into
`__TEXT` cannot be done by simply writing bytes at the end of the file. There are
two ways out, and they differ in what they cost:

**(A) Reserve the tail of `__TEXT` inside the template.** The template carries a
placeholder section of a fixed maximum size, placed inside `__TEXT` before
`__LINKEDIT`, with spare `section_64` slots and spare `sizeofcmds` room in the
header. At patch time SwitchForge rewrites the placeholder's `sectname` and
`sectname`-adjacent fields, writes the module's bytes into the reserved file
region, and adds the `__DM…W` segment at the end of the file.

- Cost: the template is as large as the reservation, for every game, whether or
  not it needs it. A game whose text is larger than the reservation cannot be
  built, and that is a hard failure the app must report rather than a limit to
  work around.
- Nothing else in the file moves, so every existing offset stays valid.

**(B) Append a new executable segment at the end of the file, and teach the host
to find the sections there.** The appended segment carries `x0`, `x1` and `x2` as
well as `__img`… except that it cannot: `x0` must be found under `__TEXT`. So the
host's lookup has to change.

The host's lookup is `getsectiondata(IMAGE_MH, "__TEXT", sx0, &z0)`, which matches
a segment name exactly. Since SwitchForge builds the template from its own vendored
host sources, it can replace that call with its own function that scans the load
commands for a section by *sectname*, accepting `__TEXT` or a SwitchForge-specific
segment name. The executable-segment requirement is then met by giving the new
segment `initprot = r-x`.

- Cost: a small, explicit deviation from upstream's loader, in code this project
  owns and builds. Two executable segments are fine for sideloading; ITMS-90999 is
  an App Store submission rule, not a loader rule.
- Benefit: no size limit, no oversized template, and nothing in the file moves.

**(B) is the route that scales**, and it is the one worth testing first. (A) stays
as the fallback that keeps upstream's loader untouched.

**`MachOWriter` implements (B).** It creates one new `LC_SEGMENT_64` per planned
segment, each holding only sections whose `segname` is that segment's name, with
`initprot` of `r-x` for the module's code and `rw` for `__img`. Nothing in the file
moves. The cost that (B) names — a host lookup that does not assume `__TEXT` — is
paid later, when the host is vendored; it is not paid by the writer.

The proof of concept deliberately uses a segment name of its own, `__DMPOCT`, rather
than `__TEXT`, so that a successful device run also proves the new segment is
reachable at all. If the marker came back only from `__TEXT` and never from a new
segment, route (B) would be dead and (A) would be the only option.

### What upstream's own linker output contains

Read from `dm/ios/tools/gen_embed.py` and `dm/host/loader.c` in nxnative at
`0c07813`, rather than inferred. For one module `<name>` the generated assembly is:

| Section | Segment | Contents |
|---|---|---|
| `__dm<name>x0` | `__TEXT` | original text, `[0, round16K(TEXT_END))` |
| `__img` | `__DM<name>W` | read/write: rest of ro + data + bss, `[round16K(TEXT_END), PATCH_OFF)` |
| `__dm<name>x1` | `__TEXT` | patch area, `[PATCH_OFF, round16K(end of file))` |
| `__dm<name>x2` | `__TEXT` | only with a back patch area: the last `BACK_LEN` bytes |

Three facts follow, and two of them change what this document assumed:

1. **The code sections really are in `__TEXT`**, and the loader really does call
   `getsectiondata(IMAGE_MH, "__TEXT", "__dm<name>x0", &z0)`. So a section appended
   under a new segment name is *not* what upstream produces, and the host's lookup
   has to be this project's own — which is why (B) below costs a host change.
2. **Upstream is limited to one executable segment, deliberately.** `gen_embed.py`
   line 1: *"code going into the single executable segment `__TEXT` only (Apple
   ITMS-90999: only one segment with execute permission is allowed)"*. That rule is
   App Store submission validation, not a dyld rule, and a sideloaded IPA never goes
   through it — but it is the reason upstream cannot do what (B) does, and it is
   worth knowing before assuming the two designs are interchangeable.
3. **The whole image is remapped at run time.** The pieces are not adjacent in the
   executable; `loader.c` reserves one contiguous address range and `vm_remap`s them
   back at their original relative offsets, so PC-relative addressing inside the game
   needs no fixups. That is why each piece must be 16 KB aligned at both ends, which
   is the alignment `MachO` and `MachOWriter` enforce.

Two limits from the same source are worth recording because they bound the design: a
Mach-O holds at most 255 sections, so the game's separately loaded NRO modules are
*packed* into `__dm_nro_x0` / `__DM_NRO_W,__img` / `__dm_nro_x1` with a table in
`__DATA,__dm_nro_tab` (three sections per module would pass 255 for a game with 98
of them); and a game whose code comes through `nn::jit` gets a captured image in
`__TEXT,__dm_jit`. A generator that appends one segment per module would hit the
section limit on exactly the games upstream had to work around.

## What has to be true, and its state

| Requirement | State |
|---|---|
| The host builds from source in CI without a Mac in the loop | CI already builds an iOS app on a macOS runner; the host sources are **not vendored yet** |
| A Mach-O can be parsed and structurally validated | **Built and unit-tested** |
| A Mach-O can be extended without moving existing content | **Built, unit-tested, and run on the real app executable in CI** |
| Load-command space can be reserved at template build time | **Solved without reservation**: the writer measures the linker's own padding and refuses when it is short. The real template will need `-Wl,-headerpad_max_install_names` or an explicit pad |
| The signer can still sign the result | **Signs, but fails validation.** `codesign --force --sign -` accepts the rewritten bundle; `codesign --verify --deep --strict` then reports `main executable failed strict validation`, while the unrewritten app IPA in the same run passes. **This is the current blocker** |
| `getsectiondata` can find a section in an appended segment | **Built**; needs one sideloaded run, which cannot happen until the line above passes |
| iOS accepts a bundle whose executable was rewritten after linking | **Unverified**, and now unreachable: nothing gets past the signer's own check |
| Section and segment names fit 16 bytes | A hard limit `gen_embed.py` asserts, and `MachO` enforces it |
| The whole thing is legal to distribute | Yes: no Apple SDK, no Apple binaries, no game data ships. The template is built from MIT-licensed host sources by the project's own CI |

## Code signing

Appending at the very end of the file leaves every existing offset valid, so the
existing `LC_CODE_SIGNATURE` blob would still describe the pages it was made for.
`MachOWriter` therefore **removes** it rather than leaving it stale:

1. every load command except `LC_CODE_SIGNATURE` is copied, in order;
2. `__LINKEDIT`'s file size is shrunk to the bytes before the blob, so the segment
   no longer claims it — its **virtual** size is left alone, which keeps the address
   range reserved so nothing new can be placed inside it;
3. the file is truncated where the blob began, so the stale hashes are gone rather
   than contradicted;
4. the new commands are written into the header padding, and **16 bytes of that
   padding are held back** for the `LC_CODE_SIGNATURE` the signer will add. Without
   that reserve a writer could fill the padding exactly and produce a structurally
   perfect file that `codesign` refuses — a failure this project would otherwise
   only find on the phone.

What CI does with the result, which is what a sideloader does:

- copies the built `.app`, rewrites its executable, removes `_CodeSignature/`,
- runs `codesign --force --deep --sign -`, then `codesign --verify --deep --strict`.

That succeeds today for a rewritten executable, on the CI runner. It is still
**unverified** whether a sideloader on a phone re-signs a Mach-O whose load commands
were written on the device rather than by a linker. The `machotest` IPA exists to
answer exactly that, and it is the next thing to run.

### The one thing that could still break it: `__LINKEDIT`

Appending after the end of the file is what keeps every existing offset valid. It
also means the new segments sit **after** `__LINKEDIT` in the file, and that is the
part of this design that has not been checked against a real signer.

`codesign` puts its signature at the end of the file, and to do that it extends
`__LINKEDIT` to cover everything from that segment's file offset to the new end —
which, in a rewritten executable, includes the appended segments. A linker and
`codesign_allocate` both keep a segment's `vmsize` at least as large as its
`filesize`. If both of those hold, `__LINKEDIT`'s **virtual** range grows over the
appended segments, and dyld rejects a Mach-O whose segments overlap.

This was written down as the question the device run would settle. It has since been
settled earlier than that, and by the second of the three outcomes:

| What happens | What it means |
|---|---|
| It launches, and `getsectiondata` returns the marker | The layout is fine as it is. Nothing to change. |
| **`codesign` refuses the rewritten bundle** | **Measured.** CI caught it in the packaging step. |
| It installs but iOS does not launch it, or dyld reports an overlap | The writer must place the new segments **before** `__LINKEDIT` and move `__LINKEDIT` after them. |

**What was measured, in CI, on the real rewritten executable.** `codesign --force
--sign -` succeeded and `codesign --verify --deep --strict` then failed with
`main executable failed strict validation`. Everything before that passed on the
same run: the unit tests, the device build, the ordinary app IPA (signed and strictly
verified), and the writer's own `otool` proof that the three sections are where it
says. So the failure belongs to the appended-segment layout, not to the writer's
arithmetic, the toolchain or the app.

That narrows it to the mechanism described above: the appended segments are after
`__LINKEDIT` in the file, and the signer has to make `__LINKEDIT` cover the end of
the file, which is now their bytes. Two things are still to be told apart by
measurement rather than assumed, and the packaging step now prints the numbers for
both — every segment's `vmaddr`/`vmsize` and `fileoff`/`filesize`, before and after
signing:

- **`__LINKEDIT` grows over them.** Then either a reserved gap in the file and in
  virtual memory is enough (cheap, a few lines in the writer), or it is not, because
  a segment may not have another segment's bytes inside its file range at all.
- **The signer refuses content it does not cover.** Then a gap cannot help and the
  only fix is the reordering below.

The reordering is the expensive one, which is why the writer was not changed on a
guess. Moving `__LINKEDIT` means adding one delta to every offset that points into
it: `LC_SYMTAB`'s two, `LC_DYSYMTAB`'s several, `LC_DYLD_INFO_ONLY`'s three,
`LC_FUNCTION_STARTS`, `LC_DATA_IN_CODE`, `LC_DYLD_EXPORTS_TRIE` and
`LC_DYLD_CHAINED_FIXUPS`. Each is an absolute file offset, so one missed offset
gives a binary that signs cleanly and crashes on launch.

One consequence of this failure is already fixed: the packaging step used to sit
before the upload, so a failing experiment meant no IPA was published at all. The app
IPA is now attached first, and the experiment's failure is reported after it. An open
research question costs the user a device test, not the build.

## What has been built

`MachO` (`App/Sources/Backend/MachO/MachO.swift`) reads a 64-bit executable's
header, every load command, every `LC_SEGMENT_64` with its `section_64` records, and
`LC_CODE_SIGNATURE`, and checks:

- every command's size is a multiple of 8, they add up to `sizeofcmds`, and they do
  not run past the file;
- `ncmds` matches what is actually there;
- every segment is page aligned and inside the file;
- no two segments overlap in the file or in memory;
- every section's `segname` **is** its containing segment's name — the rule this
  document got wrong once;
- every section lies inside its segment, in both the file and memory, and honours
  its own `align`;
- no name fills the whole 16-byte field, which would leave it unterminated;
- the code signature does not overlap section content;
- the sections `loader.c` looks for are present, 16 KB aligned, with the code in an
  executable segment and `__img` in a read/write one.

It also reports the spare room between the end of the load commands and the first
byte of content, which is the budget any added command has to fit in.

`MachOWriter` (`MachO/MachOWriter.swift`) is the other half. Given a parsed image
and a list of segments to add, it produces a new file in which:

- nothing existing moved — every original section keeps its offset, address and
  bytes, which is checked after writing rather than assumed;
- each new section is in a segment whose name **is** its `segname`, and its size,
  offset and address are multiples of 16 KB;
- the code's segment is `r-x` and `__img`'s is `rw`, so only one segment is
  executable;
- the new content is placed after the old end of file and after the highest segment
  in memory, so no existing range is touched;
- the stale signature and its blob are gone and the signer's room is reserved;
- the result is parsed again from scratch, put through every rule above, and each
  new section is looked up by its exact `(segment, section)` pair and compared with
  where it was meant to go.

`MachOSelfTest` (`MachO/MachOSelfTest.swift`) is the device half: it reads this
build's own executable, and asks `getsectiondata` for the section a patcher would
add. On the ordinary IPA it reports that the section is absent, which is correct
rather than a failure.

### What has been run

| Check | Where | Result |
|---|---|---|
| The writer on synthetic executables, in both directions | `App/Tests/MachOWriterTests.swift` | passes in CI |
| The writer on the **real** `SwitchForge` executable | `.github/workflows/build.yml` | runs in CI |
| The result read by Apple's `otool` (segments, sections, no `LC_CODE_SIGNATURE`, marker at the reported offset) | same workflow step | runs in CI |
| The rewritten bundle re-signed and verified with `codesign` | same workflow step | runs in CI |
| iOS launches a rewritten executable | `machotest` IPA on a device | **not yet** |
| `getsectiondata` returns the marker | Settings › Executable on a device | **not yet** |

The last two are the whole remaining question. Everything up to them is answered.

## The experiment that settles it

1. Download `SwitchForge-machotest-<version>-<build>.ipa` from the `builds` draft
   release. Its executable is the ordinary build's, rewritten by `MachOWriter` and
   then ad-hoc signed, and it carries `__DMPOCT,__dmpocx0` holding `53 57 46 4F 52
   47 45`.
2. Sideload it beside the ordinary build (it has its own bundle identifier,
   `com.shplash.switchforge.machotest`, so it installs rather than replaces).
3. Open Settings › Executable and tap **Check the executable's sections**.
4. If it launches and reports "Section in file: yes, Section in memory: yes, Marker
   matches: yes", the architecture is proven: iOS accepted a load-command table
   written after linking, and `getsectiondata` returned the appended bytes.

If it fails, the failure is specific and each case has a next step: an app that
does not install points at the signature; one that installs and does not launch
points at the layout dyld validates; one that launches and finds the section in the
file but not in memory points at the segment's protection or the page mapping. The
report says which of those happened, so the next change is a response to evidence
rather than a guess.

Only after that is worth porting `patch_nso.py`, `shader_split.py`, the Ryujinx
translator or SPIRV-Cross.

## The honest state

The writer is built, tested, and exercised on a real executable. What is **not**
proven is that iOS loads the result — and until a `machotest` build has been
sideloaded and reported its marker, nothing here should be read as a claim that a
game will launch. The furthest verified stage of the product is still extraction.

## The rejected alternatives, and why

**Compiling and linking on the device (clang + ld64.lld under an ARM64 Linux
runtime).** Rejected as the primary route: it needs Apple's iPhoneOS SDK on the
phone, which cannot be redistributed and which the user — who has no computer —
cannot legally obtain without one. It also requires running clang under
emulation, which is slow and adds a large Linux runtime to the app. It stays on
the table only as a route for users who already own a Mac and want to supply
their own SDK.

**Dynamic loading of the game's code at run time.** Rejected on evidence, not
preference: consequence (B). iOS will not let unsigned native code be mapped
executable, and `loader.c` is explicitly built around embedding as signed
segments instead.

**Asking the user for a Mac.** Rejected by the product requirement.
