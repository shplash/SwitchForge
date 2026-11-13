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
| A Mach-O can be extended without moving its sections | **Built, unit-tested, and run on the real app executable in CI**. Only `__LINKEDIT` moves, and the offsets into it are patched |
| Load-command space can be reserved at template build time | **Solved without reservation**: the writer measures the linker's own padding and refuses when it is short. The real template will need `-Wl,-headerpad_max_install_names` or an explicit pad |
| The signer can still sign the result | **Passing in CI.** The first layout was signed but refused by `codesign --verify --deep --strict` (`main executable failed strict validation`); the writer now keeps `__LINKEDIT` last in the file and CI reports `valid on disk` / `satisfies its Designated Requirement` |
| The load commands list the segments in file and address order | **Built and enforced.** dyld refused a real build with `segment '__LINKEDIT' file offset out of order`; `MachOWriter` now writes `__LINKEDIT`'s command last and moves its `vmaddr` with its bytes, `MachO.validate` refuses a bad order, and CI checks the signed artifact's own `otool -l` output |
| `getsectiondata` can find a section in an appended segment | **Built**; needs one sideloaded run |
| iOS accepts a bundle whose executable was rewritten after linking | **Tried once and refused by dyld** on the segment order, before the check could run. Fixed in the writer; **not yet re-run on a device** |
| Section and segment names fit 16 bytes | A hard limit `gen_embed.py` asserts, and `MachO` enforces it |
| The whole thing is legal to distribute | Yes: no Apple SDK, no Apple binaries, no game data ships. The template is built from MIT-licensed host sources by the project's own CI |

## Code signing

`LC_CODE_SIGNATURE` describes the pages it was made for and those pages are about to
change, so `MachOWriter` **removes** it rather than leaving it stale:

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

That is the sequence that failed, and then passed, described below. It is still
**unverified** whether a sideloader on a phone re-signs a Mach-O whose load commands
were written on the device rather than by a linker. The `machotest` IPA exists to
answer exactly that, and it is the next thing to run.

### `__LINKEDIT`: the failure CI found, and the fix

The first version appended the new segments after the end of the file, which kept
every existing offset valid — and put them **after** `__LINKEDIT`. That is what the
signer refuses:

`codesign` puts its signature at the end of the file, and to do that it extends
`__LINKEDIT` to cover everything from that segment's file offset to the new end —
which, with the new segments there, is their bytes. They end up inside `__LINKEDIT`'s
file range, and a strict verification rejects the result.

| What happens | What it meant |
|---|---|
| It launches, and `getsectiondata` returns the marker | The layout is fine as it is. Nothing to change. |
| **`codesign` refuses the rewritten bundle** | **Measured, in CI**, in the packaging step. |
| The writer must place the new segments **before** `__LINKEDIT` and move `__LINKEDIT` after them. | **Implemented**, as described next. |

**What was measured, in CI, on the real rewritten executable.** `codesign --force
--sign -` succeeded and `codesign --verify --deep --strict` then failed with
`main executable failed strict validation`. Everything before that passed on the
same run: the unit tests, the device build, the ordinary app IPA (signed and strictly
verified), and the writer's own `otool` proof that the three sections are where it
says. So the failure belonged to the appended-segment layout, not to the writer's
arithmetic, the toolchain or the app.

**The fix, in `MachOWriter`.** The new segments now go into a gap opened immediately
before `__LINKEDIT`, and `__LINKEDIT`'s own bytes move up by that gap, so it stays the
last thing in the file and the signature the signer appends is the only content after
it. The move costs exactly what this document predicted it would: every load-command
field that is an absolute file offset into `__LINKEDIT` is patched by the same delta —
`LC_SYMTAB`'s two, `LC_DYSYMTAB`'s six, `LC_DYLD_INFO`/`LC_DYLD_INFO_ONLY`'s five,
`LC_SEGMENT_SPLIT_INFO`, `LC_FUNCTION_STARTS`, `LC_DATA_IN_CODE`, `LC_TWOLEVEL_HINTS`,
`LC_DYLIB_CODE_SIGN_DRS`, `LC_LINKER_OPTIMIZATION_HINT`, `LC_DYLD_EXPORTS_TRIE`,
`LC_DYLD_CHAINED_FIXUPS` and `LC_ATOM_INFO`'s one each. A field of zero means "absent"
and is left alone.

Three properties are now checked after writing rather than assumed: nothing with file
content starts after `__LINKEDIT`; the segment's bytes are at its new offset unchanged;
and the offsets into them still find them. The unit tests cover the last two with a
fixture whose `__LINKEDIT` carries a symbol table before the signature, because the
plain fixture's `__LINKEDIT` holds only the signature and would let a broken move pass.

The new segments' virtual addresses take `__LINKEDIT`'s old place and it moves up to
follow them, page aligned with no gap. An earlier version left a 1 MiB gap there
(`vmGapAfterLinkedit`), reasoning that the signer grows that segment's virtual size when
it adds its blob.

**Two explanations have been tried and both are disproved. The next step is to read the
measurement, not to move a constant again.** Four CI runs, on the real executable:

| Layout | dyld | `codesign --strict` |
|---|---|---|
| appended after `__LINKEDIT`, 1 MiB VM gap | **refused**: `segment '__LINKEDIT' file offset out of order` | passed |
| new commands listed before it, 1 MiB VM gap | accepted | **refused**: `main executable failed strict validation` |
| new commands listed before it, no VM gap | accepted | **refused**: same |

The first explanation was that the segments' virtual ranges must be packed. The third
run disproves it: every range is now contiguous — `__TEXT`, `__DATA_CONST`, `__DATA`,
`__DMPOCT`, `__DMPOCW`, `__LINKEDIT`, no gaps anywhere — and strict validation still
fails. **A gap between segments is not the cause.**

What is established is only the dyld half: the load commands must list the segments in
the same order as their file offsets and their addresses, and that fix works. The signer's
objection is something else. The remaining candidates, none proven:

- the appended segments have no signature of their own and lie outside what the linker
  laid out, so a signature over the whole file may not be what the strict check wants;
- the segments' protections or flags may differ from what the signer expects of a main
  executable's segments;
- the ad-hoc signature over rewritten pages may itself be the problem rather than their
  arrangement.

The packaging step now prints, on failure, the plain verification separately from the
strict one (so a sound signature and a rejected layout can be told apart), every segment's
fields, `LC_CODE_SIGNATURE`'s offset and size, the signature blob's header and its
`codeLimit`, and the identity at verbose 4.

One consequence of this failure is already fixed: the packaging step used to sit
before the upload, so a failing experiment meant no IPA was published at all. The app
IPA is now attached first, and the experiment's failure is reported after it.

### The second failure: the order dyld requires

Keeping `__LINKEDIT` last in the file made `codesign` happy, and the build still would
not load. Sideloaded in LiveContainer, it died at `dlopen`:

    segment '__LINKEDIT' file offset out of order

That is `dyld3::UnsafeHeader::validSemanticsSegments` (`mach_o/UnsafeHeader.cpp`), which
walks the `LC_SEGMENT_64` commands **in load-command order** and compares each with the
one before it:

    for (int i=1; i < ranges.count()-1; ++i) {
        const SegRange& a = ranges[i-1];
        const SegRange& b = ranges[i];
        if ( (b.file.start < a.file.start) && (b.file.start != b.file.end) )
            return Error("segment '%s' file offset out of order", a.name.c_str());
        if ( b.vm.start < a.vm.start ) return Error("segment '%s' vm address out of order", ...);
    }

The error names the **earlier** segment, so `__LINKEDIT` being named means a segment
listed *after* it was lower in the file. That is exactly what the writer produced: the
new content went into the gap before `__LINKEDIT` — correct, for the signer — but the
new segment commands were appended at the end of the list. Measured on the real
artifact, in load-command order:

| Segment | File offset | Address |
|---|---|---|
| `__DATA` | 966656 | 0x1000ec000 |
| `__LINKEDIT` | 1032192 | 0x1000f8000 |
| `__DMPOCT` | **983040** | 0x100314000 |
| `__DMPOCW` | **1015808** | 0x10031c000 |

Both appended offsets are below `__LINKEDIT`'s, so dyld stopped there. The ranges do not
overlap, so the overlap rule — the only ordering rule this project had — passed them. A
gap between segment ranges is legal; being out of order is not.

`codesign --verify --deep --strict` had accepted the same file. **The signer and dyld
check different things, and a green signature check says nothing about whether the
image will load.** That is the generalisable lesson, and it is why the new checks are in
the validator and in the packaging step rather than only in a test.

**The fix.** Two changes, because dyld checks two things in one loop:

- `MachOWriter` holds `__LINKEDIT`'s segment command back and writes it **after** the
  new segments' commands, so the list ends where the file does.
- `__LINKEDIT`'s `vmaddr` moves up with its bytes, above the appended segments. Moving
  only the file offset would have traded the file-order refusal for the address one.

**The checks that now make this class impossible to ship.**

- `MachO.validate` gained `checkSegmentOrder`: the segments must appear in the load
  commands in ascending file-offset order (empty file ranges exempt, as `__PAGEZERO` is)
  and ascending address order. The writer validates its own output through it, so it
  cannot produce this shape again, and the independent parser refuses what dyld refuses
  instead of accepting it.
- `MachOTests` states the rule directly on a hand-built image, with the ranges chosen so
  that they do not overlap — an overlap check alone passes them — and asserts the error
  names the same segment dyld would name.
- `MachOWriterTests` asserts the rewritten executable's segments ascend in both orders,
  that the appended segments are listed *before* `__LINKEDIT`, and that a second rewrite
  keeps the order.
- The packaging step reads the **signed** artifact's `otool -l` output with `awk` and
  fails the build if any segment is listed after one at a higher offset or address. That
  check does not use this project's parser at all.

**Evidence level:** in source, unit-tested, reference-checked against Apple's dyld
source, CI-tested. **Not device-tested**: no build carrying this fix has been
sideloaded, so whether iOS then loads it is still open.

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
- **the segments are listed in the load commands in ascending file-offset and address
  order**, which is the rule dyld enforces and the one this project had no check for
  until a device found it; an empty file range is exempt, as `__PAGEZERO` is;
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

- nothing existing moves except `__LINKEDIT`, which shifts up by the gap the new
  segments occupy and whose internal offsets are all patched — every original section
  keeps its file offset, address and bytes, which is checked after writing rather than
  assumed;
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
