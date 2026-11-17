# Troubleshooting

## "There is no `MH_EXECUTE` in this app's bundle"

The link stage needs the app's own executable as the template the game's code is written
into, and this copy of the app does not have one. The note names the type it found. If it
says `MH_DYLIB`, the app was installed by a tool that runs it as a **library** —
LiveContainer and the other dylib-converting sideloaders do that — and a library is not a
program, so there is nothing for the game's code to be part of. Install the same IPA as an
ordinary app (SideStore, AltStore, Feather, TrollStore) and run the build again.

The build does not stop: it carries on and writes an IPA that does not have the game's code
in it. That is deliberate. A stage that stopped the run here would mean the packaging stages
never ran, so a build would produce nothing at all rather than something honest.

**What this build now tries first.** The bundle is searched for any file whose header is
`MH_EXECUTE` before the stage gives up, and the app's own binary is offered back as a
program when an installer relabelled it: the header field is read as `MH_EXECUTE` and no
other byte changes. That recovery is allowed only when the file holds `LC_MAIN`, the entry
point a linker writes for a program and not for a library, and it validates as an executable
carrying `__TEXT,__dmcode`. A real library fails that test. Whether iOS launches such a file
from a bundle has not been tried; the build's note says so.

Settings › Executable now shows the type this copy of the app really has.

## The app says a stage is blocked

Each blocked stage names the component it is missing. Nothing is broken: those stages have
not been implemented, and a build stops at the first one rather than pretending to continue.
See `docs/compatibility.md` for the full list.

## "No file in this import was recognised as a Switch package"

The importer identifies files by their first bytes, not their extension:

- `PFS0` at offset 0 — an NSP (and an NSZ, which keeps the header)
- `HEAD` at offset 0x100 — an XCI (and an XCZ)
- `NUP` at offset 0 — a Switch 2 container

If your files are `.nsp`/`.xci` and still fail, they may be an archive that
contains them (a ZIP or a RAR), which has to be unpacked first. The Files app can
do that for a ZIP.

## "Not enough free space"

The import stage requires twice the game's size plus 10 GB before it will start.
That is not conservative for its own sake: upstream's builds need about twice the
game's size plus 10 GB, because the extraction, the shader library and the packed
output coexist. Free space, or use a smaller game.

## The Metal test fails

- "This device reports no Metal device": the app cannot compile shaders here at
  all. On a simulator without Metal support this is expected; on a device it
  should not happen.
- A compile error naming a line: the source is the built-in self-test, so this
  indicates a real problem with the Metal toolchain on that OS version. The error
  text is worth reporting.

## A build was interrupted

iOS suspends apps in the background and can terminate them. A build that was
running when the app stopped is shown as failed, with a note saying so. Start it
again. Background execution is not attempted, because promising a long build that
iOS will silently suspend would be worse than not promising it.

## Keys

- "No `name = value` key lines were found": the file is not a `prod.keys`.
- "No master_key_XX entries": the file is not a usable key set for retail games.
- The summary shows only names. If you need to know whether a specific key is
  present, the list of names in the summary answers it without exposing values.

## A CI run is stuck "in progress" and cannot be cancelled

Two different problems look like this, and only one of them is in the workflow.

**A test step that fails but never finishes.** `xcodebuild test` launches the
app as the bundle's test host, prints its failures, and then waits for that app
process to exit. When tests fail the app can stay alive, so the step is already
failed while the job still reports "in progress", and Cancel does nothing because
GitHub believes work is happening. The unit-test bundle therefore has no test
host: it compiles the package layer into itself and runs as logic tests. The step
also carries its own `timeout-minutes`.

**A run whose runner was lost.** If a hosted runner disappears, the job stays
"in progress" past its own `timeout-minutes`, and it cannot be cancelled because
there is no live runner to deliver the cancel to. Worse, it keeps holding the
workflow's `concurrency` group, so every later run sits queued behind it and
never starts — the queue looks like a capacity problem and is not one.

The concurrency group names in `.github/workflows/` are versioned
(`switchforge-ipa-v5`) for exactly this: a new run joins a group the orphan does
not own and starts at once. If it happens again, bump the suffix in a commit.
GitHub reaps orphaned jobs on its own eventually, but "eventually" is not a
schedule to wait on.

## Reporting a bug

A build produces two different logs, and they are for different readers:

- **The build screen's log** is the summary: one line per step. It is what you
  watch while a build runs.
- **Full diagnostics** (Builds → a build → Full diagnostics) is everything: every
  offset, hash, key *label* and refusal, in the order it happened, written to
  `Documents/SwitchForge/Builds/<build id>/diagnostics.log` as it happens. It is
  the file to send when something fails, and it is the only witness a failure on a
  phone has — there is no debugger behind it.

What it holds, and why each part is there:

- **The header**: app version, iOS version, hardware model (`iPhone16,1` and so
  on), core count, memory, free space. A failure on an A17 Pro and a failure on an
  A14 are different bugs, and without this line a log cannot be read.
- **One line per stage** with how long it took and how it ended.
- **Every package and NCA** with its content type, title ID, master key revision,
  section list and offsets.
- **The IVFC chain level by level**, and on a mismatch *both* hashes — the expected
  one from the hash table and the one the data actually produced. That is what
  tells a wrong key from a wrong offset.
- **Every file** written from the RomFS with its size and SHA-256, sampled so a
  300,000-file game stays readable (the first twenty are always kept, which is
  where a failure usually is).
- **The image's** identity line and sizes, and **Metal's** device, function names
  and timings.

What it never holds: a key value, a title key or decrypted key bytes. The section
reader reports its key's *length* and not its contents, and `Diagnostics.redact()`
is applied to anything a caller did not build itself.

Two limits worth knowing when you read one. The file stops at 64 MB and says so.
And if iOS kills the app mid-build, the log simply ends — a line is appended on the
next launch saying the app was stopped while the build was running, so a log that
stops abruptly is not mistaken for one that finished.

Include:

- The device and iOS version (the diagnostics header has both).
- The stage that stopped and the note it gave.
- **Full diagnostics**, not only the summary.

Do not attach game files, keys or screenshots containing them.
