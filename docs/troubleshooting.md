# Troubleshooting

## The app says a stage is blocked

That is the intended behaviour. Each blocked stage names the component it is
missing. Nothing is broken: those stages have not been implemented, and a build
stops at the first one rather than pretending to continue. See
`docs/compatibility.md` for the full list.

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

## Reporting a bug

Include:

- The device and iOS version.
- The stage that stopped and the note it gave.
- The exported log from the build screen (Share → Export log).

Do not attach game files, keys or screenshots containing them.
