#!/usr/bin/env bash
# Cheap structural checks that run before the Xcode build.
#
# These are not a test suite. They catch the mistakes that are easy to make in
# this project and expensive to find in CI: a stage that claims success without
# doing work, a key value leaking into a stored summary, and files the app
# expects to exist.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

fail=0
failures=()
ok()   { echo "  ok   $*"; }
bad()  { echo "  FAIL $*"; failures+=("$*"); fail=1; }

echo "Files"
for f in App/Sources/SwitchForgeApp.swift \
         App/Sources/Model/Models.swift \
         App/Sources/Model/AppModel.swift \
         App/Sources/Model/Storage.swift \
         App/Sources/Backend/BuildPipeline.swift \
         App/Sources/Backend/Diagnostics.swift \
         App/Sources/Backend/CancellationToken.swift \
         App/Sources/Backend/PipelineRunner.swift \
         App/Sources/Backend/MetalCompiler.swift \
         App/Sources/Backend/PackageInspector.swift \
         App/Sources/Backend/KeyFileInspector.swift \
         App/Sources/Backend/Package/AESXTS.swift \
         App/Sources/Backend/Package/AESCTR.swift \
         App/Sources/Backend/Package/KeySet.swift \
         App/Sources/Backend/Package/PFS0.swift \
         App/Sources/Backend/Package/NCAHeader.swift \
         App/Sources/Backend/Package/NCADecryptor.swift \
         App/Sources/Backend/Package/PackageScanner.swift \
         App/Sources/Backend/Package/ExeFSExtractor.swift \
         App/Sources/Backend/Package/NSO.swift \
         App/Sources/Backend/Package/ProgramTitle.swift \
         App/Sources/Backend/Package/SectionReader.swift \
         App/Sources/Backend/Package/IVFC.swift \
         App/Sources/Backend/Package/RomFS.swift \
         App/Sources/Backend/Package/RomFSExtractor.swift \
         App/Sources/Backend/MachO/MachO.swift \
         App/Sources/Backend/MachO/MachOWriter.swift \
         App/Sources/Backend/MachO/EmbedPlanner.swift \
         App/Sources/Backend/MachO/MachOSelfTest.swift \
         App/Sources/Backend/MachO/ExecutableReservation.c \
         App/Sources/Backend/Archive/GameDataArchive.swift \
         App/Sources/Backend/Shaders/ShaderPackage.swift \
         App/Sources/Backend/Shaders/ShaderLibrary.swift \
         App/Sources/Backend/Shaders/ShaderSplitter.swift \
         App/Sources/Backend/Shaders/EngineArchive.swift \
         App/Sources/Backend/Host/RomFSIdentity.swift \
         App/Sources/Backend/IPA/ZipWriter.swift \
         App/Sources/Backend/IPA/IPAPackager.swift \
         App/Tests/NCADecryptorTests.swift \
         App/Tests/AESXTSKnownAnswerTests.swift \
         App/Tests/CTRCounterTests.swift \
         App/Tests/IVFCHeaderTests.swift \
         App/Tests/PFS0Tests.swift \
         App/Tests/PackageIntegrityTests.swift \
         App/Tests/RomFSTests.swift \
         App/Tests/RomFSExtractorTests.swift \
         App/Tests/MachOTests.swift \
         App/Tests/MachOWriterTests.swift \
         App/Tests/EmbedPlannerTests.swift \
         App/Tests/NSOTests.swift \
         App/Tests/GameDataArchiveTests.swift \
         App/Tests/HostImageCompatibilityTests.swift \
         App/Tests/DiagnosticsTests.swift \
         App/Tests/ExeFSExtractorTests.swift \
         App/Tests/ShaderPackageTests.swift \
         App/Tests/ShaderLibraryTests.swift \
         App/Tests/ShaderSplitterTests.swift \
         App/Tests/EngineArchiveTests.swift \
         App/Tests/RomFSIdentityTests.swift \
         App/Tests/IPAPackagingTests.swift \
         App/Tests/ProgramSelectionTests.swift \
         App/Tests/CancellationTokenTests.swift \
         App/Tests/TicketSignatureTests.swift \
         App/Tests/PipelineRunnerTests.swift \
         App/Tests/Fixtures/SyntheticPackage.swift \
         App/Tests/Fixtures/SyntheticRomFS.swift \
         App/Tests/Fixtures/SyntheticMachO.swift \
         Scripts/macho-poc/main.swift \
         App/Sources/Views/RootView.swift \
         App/Sources/Views/DiagnosticsView.swift \
         docs/romfs-image-compatibility.md \
         docs/stages-7-10.md \
         project.yml README.md LICENSE THIRD_PARTY_NOTICES.md; do
  [ -f "$f" ] && ok "$f" || bad "$f is missing"
done

echo
echo "The tests must be part of the generated project"
if grep -q 'App/Tests' project.yml; then
  ok "App/Tests is a target in project.yml"
else
  bad "App/Tests is not in project.yml, so CI would build without running the tests"
fi

echo
echo "The bundle must carry the notices and the licence"
# The packaging step asserts THIRD_PARTY_NOTICES.md is inside the .app, so
# project.yml has to list it as a resource. This is the check that would have
# caught the first CI failure before it happened.
for f in THIRD_PARTY_NOTICES.md LICENSE; do
  if grep -q "$f" project.yml; then
    ok "$f is bundled (listed in project.yml)"
  else
    bad "$f is not listed in project.yml, so it will not be in the .app"
  fi
done

echo
echo "The generated Xcode project must not be committed"
if git ls-files --error-unmatch SwitchForge.xcodeproj >/dev/null 2>&1; then
  bad "SwitchForge.xcodeproj is tracked; it is generated from project.yml"
else
  ok "not tracked"
fi

echo
echo "No game files or keys in the repository"
if git ls-files | grep -Ei '\.(nsp|xci|nsz|xcz|nup|tik|nca|romfs)$|(^|/)prod\.keys$|(^|/)keys\.txt$' >/dev/null; then
  bad "a game file or key file is tracked"
else
  ok "none tracked"
fi

echo
echo "Key values must never be stored"
# The summary stores key *names*. If a line keeps the right-hand side of a
# prod.keys line, a secret would end up in library.json and in an exported log.
if grep -n 'components(separatedBy: "=")' App/Sources/Backend/KeyFileInspector.swift >/dev/null; then
  bad "KeyFileInspector splits on '=' in a way that may keep values; check it keeps only the left side"
else
  ok "KeyFileInspector keeps only names"
fi
if grep -rn 'print(' App/Sources/Backend/KeyFileInspector.swift >/dev/null; then
  bad "KeyFileInspector prints; key material must never reach a log"
else
  ok "KeyFileInspector does not print"
fi
# The package layer handles decrypted key bytes. A stray print or NSLog there
# would put key material in the device console and in an exported log.
if grep -rn 'print(\|NSLog(' App/Sources/Backend/Package >/dev/null; then
  bad "the package layer prints; decrypted key material must never reach a log"
else
  ok "the package layer does not print"
fi

echo
echo "Every stage must report an outcome rather than assume success"
stages=$(grep -c 'case "' App/Sources/Backend/BuildPipeline.swift || true)
[ "$stages" -ge 8 ] && ok "$stages stage cases wired" || bad "only $stages stage cases found"
# A .done note may sit on the same line or on the next one, which is how the
# longer ones are written. Grepping for `done("` alone reports those as missing.
missing_notes=$(awk '
  /return \.done\(/ {
    # An argument on the same line is a note, whether it is a literal or a variable.
    # This used to require a literal, so `return .done(note)` — which carries a note
    # just as well — was reported as a .done with nothing to say.
    rest = $0
    sub(/.*return \.done\(/, "", rest)
    gsub(/[[:space:]]+$/, "", rest)
    if (rest != "" && rest != ")") next
    getline nxt
    if (nxt ~ /^[[:space:]]*"/) next
    count++
  }
  END { print count + 0 }
' App/Sources/Backend/BuildPipeline.swift)
if [ "$missing_notes" -eq 0 ]; then
  ok "every .done carries a note"
else
  bad "$missing_notes .done outcome(s) have no note saying what they produced"
fi

echo
echo "Extraction must read back with bounded memory and publish atomically"
# The read-back that proves a written file is the file that was checked must not
# load it: a game's RomFS holds multi-gigabyte files and the phone has 8 GB shared
# with everything else. The two small reads this file is allowed are the manifest
# and the checkpoint, which are JSON and never name a path with `.path`.
if grep -n 'Data(contentsOf:.*\.path' App/Sources/Backend/Package/RomFSExtractor.swift >/dev/null; then
  bad "RomFSExtractor loads an extracted file whole; read-back must stream"
else
  ok "no extracted file is loaded whole"
fi
if grep -q 'read(upToCount:' App/Sources/Backend/Package/RomFSExtractor.swift; then
  ok "read-back hashes in bounded pieces"
else
  bad "RomFSExtractor has no bounded read; check hashFile"
fi
# An extraction is only finished when a manifest says so, and the manifest is only
# written after every file has been verified.
for name in manifestName checkpointName; do
  if grep -q "static let $name" App/Sources/Backend/Package/RomFSExtractor.swift; then
    ok "$name is defined"
  else
    bad "RomFSExtractor does not define $name"
  fi
done
if grep -q 'verifyPublished' App/Sources/Backend/Package/RomFSExtractor.swift; then
  ok "a published extraction is re-checked against its manifest"
else
  bad "nothing re-checks a published extraction"
fi

echo
echo "The game-data image must stream and publish atomically"
# The image copies the whole game. Loading a source file whole would get the app
# killed on a phone, so every read is bounded and the image is written to a staging
# folder that is renamed only after it verifies.
if grep -n 'Data(contentsOf:.*\.path' App/Sources/Backend/Archive/GameDataArchive.swift >/dev/null; then
  bad "GameDataArchive loads a file whole; every read must stream"
else
  ok "no game file is loaded whole"
fi
if grep -q 'read(upToCount:' App/Sources/Backend/Archive/GameDataArchive.swift; then
  ok "the image reads and writes in bounded pieces"
else
  bad "GameDataArchive has no bounded read"
fi
for name in manifestName imageName identityMagic; do
  if grep -q "static let $name" App/Sources/Backend/Archive/GameDataArchive.swift; then
    ok "$name is defined"
  else
    bad "GameDataArchive does not define $name"
  fi
done
# The layout is upstream's DMROMFS1, which a vendored host already reads. Writing a
# format of this project's own would mean changing the host as well.
if grep -q 'magic = Array("DMROMFS1"' App/Sources/Backend/Archive/GameDataArchive.swift; then
  ok "the image is upstream's DMROMFS1, which its host mounts"
else
  bad "the image magic is not DMROMFS1"
fi
if grep -q 'stagingFolder(for: output)' App/Sources/Backend/Archive/GameDataArchive.swift; then
  ok "the image is written to a staging folder and published by rename"
else
  bad "nothing stages the image before publishing it"
fi
if grep -q 'func verify(at folder: URL' App/Sources/Backend/Archive/GameDataArchive.swift; then
  ok "a published image is re-checked against its own manifest"
else
  bad "nothing re-checks a published image"
fi
if grep -q 'App/Sources/Backend/Archive' project.yml; then
  ok "the test target compiles the archive sources"
else
  bad "App/Sources/Backend/Archive is not in project.yml, so CI would not compile the archive tests"
fi

echo
echo "The image must be checked against the host's own reader, not only ours"
# The writer and nxnative's reader were both built from the same one-page
# description of DMROMFS1, so a round trip through this project's own reader would
# pass even if both had the same rule wrong. That is exactly how the NCA counter bug
# shipped. The compatibility tests transcribe the host's checks and run them over
# the writer's output, which is the only test here that could catch a shared mistake.
if grep -q 'romfs_image_open\|romfs_image.h' App/Tests/HostImageCompatibilityTests.swift; then
  ok "the host's loader is named in the compatibility tests"
else
  bad "nothing in the tests refers to the host's romfs_image_open"
fi
if grep -q 'struct HostImage' App/Tests/HostImageCompatibilityTests.swift; then
  ok "the host's checks are transcribed for the writer's output"
else
  bad "there is no transcription of the host's loader, so only our own reader is tested"
fi
if grep -q 'maxNameLength = 0x300' App/Sources/Backend/Archive/GameDataArchive.swift; then
  ok "the writer's name limit is the host's 0x300"
else
  bad "the writer's name limit has drifted from the host's 0x300"
fi

echo
echo "The documents must not call RomFS unbuilt"
for f in README.md docs/compatibility.md docs/architecture.md; do
  if grep -qi 'romfs is not built\|RomFS.*not built yet\|Extract game data.*Not built' "$f"; then
    bad "$f still says RomFS is not built"
  else
    ok "$f"
  fi
done

echo
echo "The Mach-O reader must enforce the rules the generator depends on"
if grep -q 'sectionSegmentMismatch' App/Sources/Backend/MachO/MachO.swift; then
  ok "a section's segname is checked against its containing segment"
else
  bad "nothing checks that a section's segname matches its segment's name"
fi
if grep -q 'maxNameBytes = 16' App/Sources/Backend/MachO/MachO.swift; then
  ok "the 16-byte name limit is recorded"
else
  bad "the 16-byte segment and section name limit is not enforced"
fi
if grep -q 'gameSectionAlignment' App/Sources/Backend/MachO/MachO.swift; then
  ok "the 16 KB alignment loader.c requires is checked"
else
  bad "nothing checks the 16 KB alignment of an embedded game section"
fi

echo
echo "The Mach-O validator must enforce the order dyld requires"
# `dyld3::UnsafeHeader::validSemanticsSegments` walks the segment commands in order and
# refuses one whose `fileoff` is below the segment listed before it, and the same for
# `vmaddr`. `codesign` does not check that at all, so a file can sign cleanly and still
# be refused before any of its code runs. Overlap checks alone do not catch it: a gap
# between the ranges is legal, being out of order is not.
if grep -q 'func checkSegmentOrder' App/Sources/Backend/MachO/MachO.swift; then
  ok "the segment order is checked"
else
  bad "nothing checks that the load commands list segments in file and address order"
fi
if grep -q 'segmentFileOrderOutOfOrder' App/Sources/Backend/MachO/MachO.swift; then
  ok "an out-of-order file offset is a refusal, not a warning"
else
  bad "an out-of-order file offset is not detected"
fi
if grep -q 'segmentAddressOrderOutOfOrder' App/Sources/Backend/MachO/MachO.swift; then
  ok "an out-of-order address is refused too, so moving one does not trade for the other"
else
  bad "an out-of-order vmaddr is not detected"
fi
# The append route's own fix: __LINKEDIT's command is held back and written last, after
# the new segments' commands, so the list matches the file.
if grep -q 'linkeditRecord' App/Sources/Backend/MachO/MachOWriter.swift; then
  ok "the writer holds __LINKEDIT's command back and writes it last"
else
  bad "the writer appends the new segment commands after __LINKEDIT's, which dyld refuses"
fi
if grep -q 'writeU64(&record, 0x18, linkeditAddress)' App/Sources/Backend/MachO/MachOWriter.swift; then
  ok "__LINKEDIT's address moves with its bytes"
else
  bad "the writer moves __LINKEDIT's file offset without moving its address"
fi

echo
echo "The detailed log must exist, stream, and never carry a key"
# A build that fails on someone else's phone has no debugger behind it. The log is
# the only witness, so it has to be real: written as events happen (not at the end,
# which a killed app loses), bounded (a 300,000-file game must not fill the phone),
# and incapable of carrying key material.
for name in tailLimit maxFileBytes; do
  if grep -q "static let $name" App/Sources/Backend/Diagnostics.swift; then
    ok "$name is defined"
  else
    bad "Diagnostics does not define $name"
  fi
done
if grep -q 'handle.write(contentsOf:' App/Sources/Backend/Diagnostics.swift; then
  ok "events are written to the file as they happen"
else
  bad "Diagnostics never writes to its file, so a killed build would lose its log"
fi
if grep -q 'func close()' App/Sources/Backend/Diagnostics.swift; then
  ok "the log has an explicit end"
else
  bad "nothing closes the log"
fi
# The one rule that must never slip: a key value in a log. The section reader is the
# only place a key is in scope, and it may log the key's length and nothing else.
if grep -q 'key.count' App/Sources/Backend/Package/SectionReader.swift; then
  ok "the section reader reports its key's length"
else
  bad "SectionReader does not report its key length, so its parameters are not logged"
fi
if grep -n 'key.map\|key\[0\]\|key.prefix\|String(decoding: key' App/Sources/Backend/Package/SectionReader.swift >/dev/null; then
  bad "SectionReader formats key bytes; a key value must never reach a log"
else
  ok "no key value is ever formatted for a log"
fi
if grep -q 'redact(' App/Sources/Backend/Diagnostics.swift; then
  ok "there is a redaction helper for text a caller did not construct"
else
  bad "Diagnostics has no redaction helper"
fi

echo
echo "The stages after extraction must carry the game's data outside the app"
# A 15 GB image inside the IPA is a file no phone can install, and it would be the
# user's own game in an archive that is easy to pass on. `main.m` mounts the image
# from the app's Documents, so the packager refuses it by name and by identity.
if grep -q 'gameDataNames' App/Sources/Backend/IPA/IPAPackager.swift; then
  ok "the packager names the files that belong to the game data"
else
  bad "the packager has no list of names that must stay out of the app"
fi
if grep -q 'case gameDataInApp' App/Sources/Backend/IPA/IPAPackager.swift; then
  ok "carrying the game data in the app is a refusal, not a warning"
else
  bad "nothing refuses to put the game data inside the app"
fi
if grep -q 'gameDataImage' App/Sources/Backend/IPA/IPAPackager.swift; then
  ok "the image is refused by identity as well as by name"
else
  bad "the packager only checks names, so a renamed image would get through"
fi

echo
echo "The shader records must be found by key, never by index"
# `dmsh_build.py` refuses a package whose records do not carry the map's keys, so
# that a package from a different split stops the build instead of translating a
# neighbour's bytes (upstream issue #1841).
if grep -q 'func record(at url: URL, key: String' App/Sources/Backend/Shaders/ShaderPackage.swift; then
  ok "a record is looked up by its key"
else
  bad "nothing looks a shader record up by key"
fi
if grep -q 'recordMagic = Array("BTCDBTCD"' App/Sources/Backend/Shaders/ShaderPackage.swift; then
  ok "the record marker is the one shader_split.py writes"
else
  bad "the shader record marker has drifted from BTCDBTCD"
fi
if grep -q 'keyLength = 8' App/Sources/Backend/Shaders/ShaderPackage.swift; then
  ok "the key is the 8 bytes at +0x08"
else
  bad "the shader key's size or offset has drifted"
fi
# shader_split.py writes a column-header line before the rows, and column 3 is
# STAGE_NAME's long word ("vertex"), not the two-letter code. A reader that missed
# either would refuse every real map.
if grep -q 'func isMapHeader' App/Sources/Backend/Shaders/ShaderPackage.swift; then
  ok "the map's column header is recognised and skipped"
else
  bad "nothing skips shader_map.tsv's column header, which is not a comment"
fi
if grep -q 'func stageCode(for' App/Sources/Backend/Shaders/ShaderPackage.swift; then
  ok "a stage is read from STAGE_NAME's long word"
else
  bad "the map's stage column is not mapped from its long word"
fi

echo
echo "The shader library must be the image the host mounts"
# `shader_lib.py` writes `b-<chain>.img` in the DMROMFS1 layout with every file's
# data aligned to 16 bytes, because Metal is handed a pointer into the mapped file.
if grep -q 'static let alignment = 16' App/Sources/Backend/Shaders/ShaderLibrary.swift; then
  ok "the library's data alignment is upstream's 16"
else
  bad "the shader library's alignment has drifted from shader_lib.py's ALIGN"
fi
if grep -q 'magic = Array("DMROMFS1"' App/Sources/Backend/Shaders/ShaderLibrary.swift; then
  ok "the library image is upstream's DMROMFS1"
else
  bad "the shader library image magic is not DMROMFS1"
fi
if grep -q 'appSuffixes' App/Sources/Backend/Shaders/ShaderLibrary.swift; then
  ok "only the files an app carries are packed"
else
  bad "nothing filters the library down to the files an app carries"
fi
if grep -q 'func verify(image' App/Sources/Backend/Shaders/ShaderLibrary.swift; then
  ok "a written library is read back before it is published"
else
  bad "nothing reads a shader library back"
fi
# shader_lib.py's PULLING suffix is _bp.metallib, and the build report _b_build.json is
# APP_LEAVE_OUT. A reader that knew only _b.metallib, or that went by suffix alone,
# would mis-handle both.
if grep -q 'pullingSuffix = "_bp.metallib"' App/Sources/Backend/Shaders/ShaderLibrary.swift; then
  ok "a pulling vertex library is a name the reader knows"
else
  bad "the pulling library suffix _bp.metallib is not handled"
fi
if grep -q 'appLeaveOut' App/Sources/Backend/Shaders/ShaderLibrary.swift; then
  ok "the build's own report is left out of an app's library"
else
  bad "APP_LEAVE_OUT is not handled, so a .json build report would be carried"
fi
# main.m sets DM_NVN_SHMAP from <App>/dm/shader_map.tsv: the libraries alone are not a
# working app.
if grep -q 'static func shaderMapPath' App/Sources/Backend/Host/RomFSIdentity.swift; then
  ok "the shader table's path is where the host loads it from"
else
  bad "nothing places dm/shader_map.tsv, which the host sets DM_NVN_SHMAP to"
fi

echo
echo "The archive must reserve a header's room before the data it describes"
# The first draft streamed the data first and wrote the header over its start,
# which corrupts every entry by one header's length. The space has to be reserved
# before the bytes are streamed into it.
if grep -q 'headerLength = 30 + nameBytes.count' App/Sources/Backend/IPA/ZipWriter.swift; then
  ok "the local header's size is computed before the data goes in"
else
  bad "nothing reserves the local header's room, so the data may be overwritten"
fi
if grep -q 'repeating: 0, count: headerLength' App/Sources/Backend/IPA/ZipWriter.swift; then
  ok "the room is reserved by emitting zeros and filling them in after"
else
  bad "the header is not reserved before the data is streamed"
fi
if grep -q 'static func verify(' App/Sources/Backend/IPA/IPAPackager.swift; then
  ok "a written IPA is read back before it is reported"
else
  bad "nothing reads a written IPA back"
fi
if grep -q 'found.mode & 0o111' App/Sources/Backend/IPA/IPAPackager.swift; then
  ok "the read-back proves the executable kept its execute bit"
else
  bad "nothing checks that the packaged executable is still executable"
fi

echo
echo "The executable must keep the one executable segment Apple allows"
# `loader.c` states the rule in its own words: "Apple allows an executable only one
# segment with execute permission (ITMS-90999)". The writer used to append a second
# executable segment for the game's code, and codesign refused the result twice for
# reasons that were never established. The route that replaced it writes into space the
# linker reserves inside __TEXT, which adds no load command at all.
if grep -q 'static func write(' App/Sources/Backend/MachO/MachOWriter.swift; then
  ok "the writer can fill a section in place, adding no load command"
else
  bad "MachOWriter has no in-place write, so the only route is the one that adds a segment"
fi
if grep -q 'section("__TEXT,__dmcode")' App/Sources/Backend/MachO/ExecutableReservation.c; then
  ok "the template reserves __TEXT,__dmcode for the game's code"
else
  bad "nothing reserves a section inside __TEXT for the game's code"
fi
if grep -q '__dmcode' Scripts/macho-poc/main.swift; then
  ok "the proof-of-concept tool writes into the reserved section"
else
  bad "machopoc does not use the reserved section"
fi
if grep -q 'ITMS-90999' .github/workflows/build.yml; then
  ok "CI names the rule the executable segment count is checked against"
else
  bad "CI does not record why one executable segment is required"
fi

echo
echo "A game module must be readable, and its build ID recorded"
# Upstream keys every per-game patch on a module build ID, so a build that cannot read
# one cannot say whether a patch exists for this dump. The reader follows nso.py's rules
# rather than this project's own idea of the format.
for name in buildID headerBytes maxLZ4Ratio zstdFlag; do
  if grep -q "$name" App/Sources/Backend/Package/NSO.swift; then
    ok "NSO defines $name"
  else
    bad "NSO does not define $name"
  fi
done
if grep -q 'func readHeader' App/Sources/Backend/Package/NSO.swift; then
  ok "a module's header can be read without holding the whole file"
else
  bad "nothing reads just an NSO header"
fi
if grep -q 'NSO.readHeader' App/Sources/Backend/Package/ExeFSExtractor.swift; then
  ok "the ExeFS extractor reads the main module's build ID"
else
  bad "extraction does not read the module's build ID"
fi
if grep -q 'onGameFacts' App/Sources/Backend/BuildPipeline.swift; then
  ok "the build ID reaches the library through the facts callback"
else
  bad "nothing carries the module build ID out of the extract stage"
fi

echo
echo "The steps after extraction must not claim an output they do not produce"
for stage in splitStage linkStage packageStage; do
  if grep -q "func $stage" App/Sources/Backend/BuildPipeline.swift; then
    ok "$stage is still a stage that reports an outcome"
  else
    bad "$stage has disappeared from BuildPipeline"
  fi
done
# Stage 7's extraction half is built; its translator is not, and that must be stated. What
# must **not** happen is the stage stopping the run: a `.blocked` here means stages 8, 9 and
# 10 never execute and no IPA is ever produced, whatever the game.
split_body=$(sed -n '/private static func splitStage/,/^    }$/p' App/Sources/Backend/BuildPipeline.swift)
if printf '%s' "$split_body" | grep -q '\.blocked('; then
  bad "splitStage blocks the run, so no game can ever reach the packaging stages"
else
  ok "the shader stage does not stop the pipeline"
fi
if printf '%s' "$split_body" | grep -q 'These are not translated'; then
  ok "the shader stage says plainly that its output is not translated"
else
  bad "the shader stage does not say that its output is not translated"
fi
# A stage that writes nothing and says it split shaders is the failure this project keeps
# having to fix, so the write and the read-back are both required by name.
if grep -q 'Data(package.bytes).write(' App/Sources/Backend/BuildPipeline.swift; then
  ok "the split stage writes the packages it reports"
else
  bad "the split stage reports shader packages without writing any"
fi
if grep -q 'ShaderPackage.records(in:' App/Sources/Backend/BuildPipeline.swift; then
  ok "the split stage reads every package back the way the next stage will"
else
  bad "the split stage never reads its own packages back"
fi
# The three containers the splitter reads, and the bound that stops it reading a whole game.
for name in controlMagic glslcMagic bnshMagic maxScannedBytes; do
  if grep -q "static let $name" App/Sources/Backend/Shaders/ShaderSplitter.swift; then
    ok "ShaderSplitter defines $name"
  else
    bad "ShaderSplitter does not define $name"
  fi
done
# A record is found by its key, so a key that is not the format's 16 hex digits would make
# a record nothing can find. The writer must refuse it rather than write a zeroed key.
if grep -q 'case badKey' App/Sources/Backend/Shaders/ShaderSplitter.swift; then
  ok "a key that cannot be written into a record is a refusal"
else
  bad "nothing refuses a malformed shader key, so a record could be written under a zeroed one"
fi
# A game built on Unity or Unreal keeps its shaders inside that engine's archive, and the
# three container readers see nothing in one. The archive readers must exist, must be
# reached from the splitter, and must name what they cannot read rather than skip it.
if grep -q 'static func recognise' App/Sources/Backend/Shaders/EngineArchive.swift; then
  ok "an engine archive is recognised by its own bytes"
else
  bad "nothing recognises an engine archive, so a Unity or Unreal game reports having no shaders"
fi
if grep -q 'EngineArchive.recognise' App/Sources/Backend/Shaders/ShaderSplitter.swift; then
  ok "the splitter opens an engine archive before reading a buffer as a shader container"
else
  bad "the splitter never opens an engine archive"
fi
# Recognised and not read has to be a named refusal, not a silent miss: that is the whole
# difference between "no shaders" and "the shaders are in a CPK".
if grep -q 'case .cpk' App/Sources/Backend/Shaders/EngineArchive.swift \
   && grep -q 'missing' App/Sources/Backend/Shaders/EngineArchive.swift; then
  ok "a container that is recognised and not read says what it needs"
else
  bad "a recognised container with no reader would be reported as a game with no shaders"
fi
# A descent through nested archives has to stop.
if grep -q 'maxArchiveDepth' App/Sources/Backend/Shaders/ShaderSplitter.swift; then
  ok "a nested archive is followed only so far"
else
  bad "nothing bounds the descent through nested archives"
fi
# The linker and the packager do real work now, so what has to hold is that each one
# either produces its file or says why not. A stage that returns .done without writing
# its output is the failure this project keeps having to fix.
if grep -q 'Data(written.bytes).write(to: linked' App/Sources/Backend/BuildPipeline.swift; then
  ok "the link stage writes the executable it reports"
else
  bad "the link stage reports a linked executable without writing one"
fi
if grep -q 'IPAPackager.write(app, to: ipa)' App/Sources/Backend/BuildPipeline.swift; then
  ok "the package stage writes the archive it reports"
else
  bad "the package stage reports an IPA without writing one"
fi

echo
echo "A template the bundle cannot offer must not stop the run"
# Measured on build 145, on a phone: `Bundle.main.executableURL` was `MH_DYLIB`, not
# `MH_EXECUTE`, because the app was installed by a tool that runs it as a library. Stage 9
# returned `.failed` — so the run ended at stage 9 of 10 and no IPA was written at all, for a
# reason that is about the install and not about the game. A template problem has to skip.
if grep -q 'static func locateTemplate' App/Sources/Backend/BuildPipeline.swift; then
  ok "the template is searched for rather than assumed to be the bundle's executable"
else
  bad "the template is still whatever Bundle.main.executableURL points at"
fi
# The declaration is `fileType(ofFileAt url:)` — a space where a call site writes a colon —
# so it is grepped by name rather than by the call-site spelling that cost a red run once.
if grep -q 'static func fileType(ofFileAt' App/Sources/Backend/MachO/MachO.swift; then
  ok "a file's Mach-O type can be read from its header alone"
else
  bad "nothing can ask what kind of Mach-O a file is without parsing it"
fi
# The refusal named "file type 6", which tells a reader nothing. The type has to be named.
if grep -q 'func fileTypeName' App/Sources/Backend/MachO/MachO.swift; then
  ok "a Mach-O file type is reported by name, not by number"
else
  bad "a Mach-O refusal would only print the file type's number"
fi
# `LC_MAIN` is written for a program and not for a library, so it is the evidence a
# relabelled program can be told from a real library by. Recovery without it is a guess.
if grep -q 'static func hasMainEntry' App/Sources/Backend/MachO/MachO.swift; then
  ok "an entry point is what separates a relabelled program from a library"
else
  bad "nothing checks for LC_MAIN, so a dylib could be treated as a program on its word"
fi
if grep -q 'static func asExecutable' App/Sources/Backend/MachO/MachO.swift; then
  ok "the header field an installer changed can be read back as MH_EXECUTE"
else
  bad "a relabelled executable cannot be read as the program it is"
fi
# The stage-level rule, checked on the body rather than on the file: a `.failed` inside
# linkStage after the template is chosen would end the run again.
link_body=$(sed -n '/private static func linkStage/,/^    private static func packageStage/p' App/Sources/Backend/BuildPipeline.swift)
if printf '%s' "$link_body" | grep -q 'noTemplateNote'; then
  ok "the link stage skips on a template it cannot use and says what to do"
else
  bad "the link stage does not skip when the bundle offers no usable template"
fi
if grep -q 'func noTemplateNote' App/Sources/Backend/BuildPipeline.swift \
   && grep -q 'dylib-converting' App/Sources/Backend/BuildPipeline.swift; then
  ok "the dylib install is named, with the remedy, rather than reported as damage"
else
  bad "nothing explains that a dylib-converting install is the cause"
fi

echo
echo "The app must not claim an IPA it did not produce"
if grep -q 'IPAPackager.write(app, to: ipa)' App/Sources/Backend/BuildPipeline.swift; then
  ok "the package stage writes the IPA through IPAPackager"
else
  bad "nothing writes an IPA, so the app could only claim one it did not produce"
fi
if grep -q 'outputPath = ' App/Sources/Model/AppModel.swift; then
  if grep -q 'func publishedIPA' App/Sources/Model/AppModel.swift; then
    ok "the output path is the .ipa the build wrote, read from its own folder"
  else
    bad "something assigns outputPath without reading a published .ipa"
  fi
else
  ok "no stage claims an output file"
fi

echo
echo "Which Program NCA is extracted must be decided from its title, not a file name"
# The extractor used to walk the game's folder in file-name order and take the first
# container holding any Program NCA. An update's package sorts beside the base game's
# and holds a Program NCA of its own, so the update could be selected — and an update's
# RomFS is a patch section, not a filesystem, so reading it as one fails its integrity
# check for a reason that has nothing to do with the key. That is the shape of the Core
# Keeper RomFS failure: ExeFS succeeded in the same run, RomFS did not.
if grep -q 'static func decide' App/Sources/Backend/Package/ProgramTitle.swift; then
  ok "the selection rule exists as a function of the parsed headers"
else
  bad "ProgramSelector.decide is missing, so nothing decides which Program NCA to use"
fi
if grep -q 'ProgramSelector.decide' App/Sources/Backend/BuildPipeline.swift; then
  ok "both extract stages decide through ProgramSelector"
else
  bad "BuildPipeline does not call ProgramSelector.decide"
fi
if grep -q 'func programCandidates' App/Sources/Backend/BuildPipeline.swift; then
  ok "every container's Program NCAs are gathered before a decision"
else
  bad "nothing gathers the candidates, so the first one found would still win"
fi
# The old shape, verbatim: take the first scan that has a Program NCA and break.
if grep -n 'if let member = scan.programNCA' App/Sources/Backend/BuildPipeline.swift >/dev/null; then
  bad "an extract stage still takes the first Program NCA it finds"
else
  ok "no stage takes the first Program NCA it finds"
fi
# A variant mask narrower than the add-on content offset makes every DLC look like its
# base game, which is how an add-on content package would be accepted as the game.
if grep -q 'static let variantMask: UInt64 = 0x1FFF' App/Sources/Backend/Package/ProgramTitle.swift; then
  ok "the title variant mask covers the add-on content bit"
else
  bad "ProgramTitle's variant mask does not cover 0x1000, so DLC would read as the base game"
fi
if grep -q 'case updateOnly' App/Sources/Backend/Package/ProgramTitle.swift; then
  ok "an update-only folder is a distinct outcome, not a generic refusal"
else
  bad "there is no updateOnly outcome, so an update-only folder cannot be reported as one"
fi

echo
echo "Cancelling a build must reach the work, and must not clear a newer build"
# A stage runs its extraction in Task.detached, which does not inherit the parent's
# cancellation: Task.isCancelled there is always false and Task.cancel() on the parent
# stops nothing. So the signal has to be an object the work asks.
if grep -q 'final class CancellationToken' App/Sources/Backend/CancellationToken.swift; then
  ok "the cancellation signal is an object the work can ask"
else
  bad "CancellationToken is missing, so cancellation cannot reach a detached extraction"
fi
if grep -q 'isCancelled: { token.isCancelled }' App/Sources/Backend/BuildPipeline.swift; then
  ok "both extractors are handed the token"
else
  bad "an extractor is not handed the token, so stopping it would not reach the work"
fi
if grep -q 'case cancelled' App/Sources/Backend/Package/ExeFSExtractor.swift; then
  ok "ExeFS extraction reports a stop as a stop, not a failure"
else
  bad "ExeFSExtractor has no cancelled outcome"
fi
# The race: cancelBuild cleared runningTask at once, so isBuilding went false and a new
# build could start while the old one still wrote files — and an older build finishing
# could then clear a newer build's reference. Clearing must be the build's own job,
# guarded by its job ID, and cancelBuild must not do it.
cancel_build=$(sed -n '/func cancelBuild()/,/^    }$/p' App/Sources/Model/AppModel.swift)
if printf '%s' "$cancel_build" | grep -q 'runningTask = nil'; then
  bad "cancelBuild clears runningTask, so the app reports itself idle while work is still running"
else
  ok "cancelBuild does not clear runningTask"
fi
if printf '%s' "$cancel_build" | grep -q 'activeToken?.cancel'; then
  ok "cancelBuild sets the token the work actually asks"
else
  bad "cancelBuild does not set the token, so the extraction would never see the stop"
fi
if grep -q 'activeJobID == jobID' App/Sources/Model/AppModel.swift; then
  ok "only the build that owns the reference may clear it"
else
  bad "nothing stops an older build from clearing a newer build's reference"
fi
if grep -q 'PipelineRunner.run' App/Sources/Model/AppModel.swift; then
  ok "the stage loop is the one the tests drive"
else
  bad "AppModel does not use PipelineRunner, so the tested loop is not the one that runs"
fi
# Naming a file in this script proves it exists, not that CI compiles it. These two are
# outside the folders the test target already lists, so they have to be listed by name.
for f in App/Sources/Backend/CancellationToken.swift App/Sources/Backend/PipelineRunner.swift; do
  if grep -q "$f" project.yml; then
    ok "$f is in the test target"
  else
    bad "$f is not in project.yml, so CI would not compile it for the tests"
  fi
done

echo
echo "A ticket's signature table must match switchbrew"
# The table was wrong for five of the seven signature types. The rights-ID match covered
# for it, which is why it went unnoticed; a test now asserts every type.
if grep -q 'static func ticketSignatureLength' App/Sources/Backend/Package/NCADecryptor.swift; then
  ok "the signature length is a function that can be tested"
else
  bad "ticketSignatureLength is missing"
fi
if grep -q 'case 0x010001, 0x010004: return 0x100' App/Sources/Backend/Package/NCADecryptor.swift; then
  ok "the RSA-2048 types are 0x100, as switchbrew gives them"
else
  bad "the RSA-2048 signature length is not 0x100"
fi
if grep -q 'case 0x010002, 0x010005: return 0x3C' App/Sources/Backend/Package/NCADecryptor.swift; then
  ok "the ECDSA types are 0x3C, as switchbrew gives them"
else
  bad "the ECDSA signature length is not 0x3C"
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "All source checks passed."
else
  echo "===== failed source checks ====="
  for message in "${failures[@]}"; do
    echo "  $message"
  done
  echo "===== end of failed source checks ====="
  echo "Source checks failed."
fi
exit "$fail"
