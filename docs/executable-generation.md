# Generating the game's executable

This is the hardest part of the product and it decides the project's shape, so it
is written down separately from the stage list.

The question: **can an iPhone turn a rewritten Switch module into a valid,
installable iOS executable without a Mac, a PC or a cloud service?**

## What the target actually is

From upstream nxnative, read directly:

1. `dm/ios/tools/gen_embed.py` does not link the game's code. It emits
   **assembly** whose only content is `.incbin` directives that copy the
   rewritten module image into named sections, 16 KB aligned:

   - `__TEXT,__dm<name>x0` — the original text
   - `__DM<name>W,__img` — the read/write part
   - `__TEXT,__dm<name>x1` — the patch area
   - `__TEXT,__dm<name>x2` — optional back patch area

2. `dm/ios/project.yml` lists `Gen/embed.S` as a source of the app target, so
   `xcodebuild` compiles that assembly and links it into the executable.

3. At run time `dm/host/loader.c` finds those sections by name:

   ```c
   x0 = getsectiondata(IMAGE_MH, "__TEXT", sx0, &z0);
   w  = getsectiondata(IMAGE_MH, dm, "__img", &zw);
   x1 = getsectiondata(IMAGE_MH, "__TEXT", sx1, &z1);
   ```

   and then `vm_remap`s them into one contiguous range.

4. `loader.c`'s own first lines state the constraint that makes this necessary:

   > The code area … is set to read-only+execute as soon as it is copied in, and
   > from then on the loader only writes data: on iOS these two blocks must be
   > embedded as is as signed code segments.

## The three consequences

**A. No symbols cross from the game into the host.** The game's code is not
linked against anything. It arrives as opaque bytes in named sections, and the
host resolves the game's imports at run time through its own HLE tables
(`__DATA,swhle`, `__DATA,swforce`). Nothing at build time needs the game's symbol
table.

**B. The bytes must be inside a signed executable.** They are not loaded from a
file and not JIT-compiled; they are `vm_remap`ped from the executable's own
mapping, which only works if the pages are already code-signed as executable.
A dynamic-loading or "load the module from Documents" design cannot work here.

**C. A linker *is* needed — but only once, and not for the game.** The host
itself (tens of thousands of lines of C/Objective-C, plus Metal) has to be
compiled against the iOS SDK. That cannot happen on the phone.

## The decision

**Ship a prebuilt generic host template, and append the game's sections to it on
the device.**

- GitHub Actions compiles the host **once**, from SwitchForge's own vendored
  host sources, into a template executable. This is SwitchForge building its own
  app — no user game data is involved, which is the line the product requirement
  draws.
- On the phone, SwitchForge takes that template and appends one new
  `LC_SEGMENT_64` containing `__dm<name>x0` / `__DM<name>W,__img` /
  `__dm<name>x1`, writes the module bytes into it, and patches the load commands
  to describe it. That is Mach-O rewriting in Swift: no compiler, no linker, no
  SDK.
- The result is unsigned. The user's sideloading tool signs the bundle, exactly
  as it already does for nxnative's own IPA.

Why this is sound, given the three consequences above:

- (A) means appending sections needs no symbol resolution and no relocation.
- (B) is satisfied: the appended segment is part of the signed executable.
- (C) is satisfied once, in CI, on SwitchForge's own code.

## What has to be true for it to work, and what is unverified

| Requirement | State |
|---|---|
| The host builds from source in CI without a Mac in the loop | CI already builds an iOS app on a macOS runner; the host sources are not vendored yet |
| A Mach-O can be extended with a new segment without moving existing content | Design is sound (append at end of file, grow `sizeofcmds` into reserved space); **not yet implemented or tested** |
| Load-command space can be reserved at template build time | Planned: the template declares one placeholder `LC_SEGMENT_64`; **not yet done** |
| The appended segment can be marked executable (`initprot` r-x) | Standard Mach-O; **not yet tested on device** |
| iOS accepts a bundle whose executable was rewritten after linking | Unverified. The sideloader re-signs, so the signature is not the issue; whether anything else validates the layout is unknown |
| `getsectiondata` finds sections added by rewriting | Expected, since it reads load commands; **not yet tested** |
| The whole thing is legal to distribute | Yes: no Apple SDK, no Apple binaries, no game data ships. The template is built from MIT-licensed host sources by the project's own CI |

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

The decision above is the most realistic route, and it is the one this project
is built around. It is **not yet proven**: no segment has been appended to a real
executable and no rewritten game has been run. Until that experiment succeeds,
the furthest verified stage of this project is extraction, and nothing here
should be read as a claim that a game will launch.

The next concrete step is a small, safe experiment that does not need a game: take
the template executable, append a segment containing a few bytes under the name
`__TEXT,__dmtestx0`, and confirm on a device that `getsectiondata` returns it and
that the app still launches.
