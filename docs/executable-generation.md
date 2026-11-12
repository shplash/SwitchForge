# Generating the game's executable

This is the hardest part of the product and it decides the project's shape, so it
is written down separately from the stage list.

The question: **can an iPhone turn a rewritten Switch module into a valid,
installable iOS executable without a Mac, a PC or a cloud service?**

Nothing in this document has been built, appended or run on a device. It records
what the upstream source actually does, what that forces, and the experiment that
would settle it.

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

## Code signing

Appending at the very end of the file leaves every existing offset valid, so the
existing `LC_CODE_SIGNATURE` blob still describes the pages it was made for and is
simply stale. The sideloader re-signs the bundle, which replaces it. SwitchForge
should nevertheless:

- never write into or before the existing signature blob;
- remove `_CodeSignature/` from the app bundle it assembles, exactly as the CI
  packaging step already does for SwitchForge's own IPA;
- verify, before publishing, that the rewritten executable still parses: header
  magic and `cputype`, every `LC_SEGMENT_64` inside the file, no overlapping file
  ranges, no overlapping virtual ranges, every section inside its segment, and
  `sizeofcmds` matching the sum of the commands.

None of this has been tried. In particular it is **unverified** whether a
sideloader re-signs a Mach-O whose load commands were written on the device
rather than by a linker.

## What has to be true for it to work, and what is unverified

| Requirement | State |
|---|---|
| The host builds from source in CI without a Mac in the loop | CI already builds an iOS app on a macOS runner; the host sources are not vendored yet |
| A Mach-O can be parsed and structurally validated | **Built and unit-tested**: `App/Sources/Backend/MachO/MachO.swift` |
| A Mach-O can be extended without moving existing content | Route (B) appends at end of file and adds load commands; **not implemented or tested** |
| Load-command space can be reserved at template build time | Planned: padding after the load commands plus spare `section_64` slots; **not done** |
| `getsectiondata` can find a section in an appended segment | Only with a modified lookup, since it matches segment names exactly; **not done** |
| iOS accepts a bundle whose executable was rewritten after linking | Unverified. The sideloader re-signs, so the signature is not the issue; whether anything else validates the layout is unknown |
| Section and segment names fit 16 bytes | A hard limit `gen_embed.py` asserts, and `MachO` enforces it |
| The whole thing is legal to distribute | Yes: no Apple SDK, no Apple binaries, no game data ships. The template is built from MIT-licensed host sources by the project's own CI |

## What is already built

`MachO` reads a 64-bit executable's header, every load command, every
`LC_SEGMENT_64` with its `section_64` records, and `LC_CODE_SIGNATURE`, and then
checks what the design depends on:

- every command's size is a multiple of 8, they add up to `sizeofcmds`, and they
  do not run past the file;
- `ncmds` matches what is actually there;
- every segment is page aligned and inside the file;
- no two segments overlap in the file or in memory;
- every section's `segname` **is** its containing segment's name — the rule this
  document got wrong once;
- every section lies inside its segment, in both the file and memory, and honours
  its own `align`;
- no name fills the whole 16-byte field, which would leave it unterminated;
- the code signature does not overlap section content;
- the sections `loader.c` looks for are present, 16 KB aligned, with the code in
  an executable segment and `__img` in a read/write one.

It also reports the spare room between the end of the load commands and the first
byte of content, which is the budget any added command has to fit in.

`App/Tests/MachOTests.swift` exercises all of that against
`App/Tests/Fixtures/SyntheticMachO.swift`, a hand-built arm64 executable with and
without the game's section layout. Each check is tested in both directions: a
correct layout passes, and the specific way of breaking it is caught by the check
that claims to catch it.

What none of that proves is that iOS will load such an executable, or that
`getsectiondata` returns bytes written by the patcher. That needs a device, and it
is the experiment below.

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

## The honest state

The decision above is the most realistic route, and it is the one this project is
built around. It is **not yet proven**: no section has been appended to a real
executable, no rewritten game has been run, and no template exists. Until that
experiment succeeds, the furthest verified stage of this project is extraction,
and nothing here should be read as a claim that a game will launch.

The next concrete step is a small, safe experiment that needs no game:

1. Build a template executable whose `__TEXT` has spare `section_64` slots and
   spare `sizeofcmds` room.
2. Append, at the end of the file, a segment containing a few bytes under the
   name `__TEXT,__dmtestx0`, and a second segment `__DMTESTW` with a section
   `__img`, and add the load commands for both.
3. Validate the result with a Mach-O parser in Swift: header, every command,
   every section inside its segment, no overlap, file offsets inside the file.
4. Sideload it, confirm the app still launches, and confirm that
   `getsectiondata` returns the exact bytes written — `53 57 46 4F 52 47 45`
   ("SWFORGE") is enough. No game code, no execution of the bytes.
5. Repeat for the `__DM…W` lookup, and for a section found through the modified
   lookup if route (B) is chosen.

Only after that is worth porting `patch_nso.py`, `shader_split.py`, the Ryujinx
translator or SPIRV-Cross.
