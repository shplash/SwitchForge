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
ok()   { echo "  ok   $*"; }
bad()  { echo "  FAIL $*"; fail=1; }

echo "Files"
for f in App/Sources/SwitchForgeApp.swift \
         App/Sources/Model/Models.swift \
         App/Sources/Model/AppModel.swift \
         App/Sources/Model/Storage.swift \
         App/Sources/Backend/BuildPipeline.swift \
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
         App/Sources/Backend/Package/SectionReader.swift \
         App/Sources/Backend/Package/IVFC.swift \
         App/Sources/Backend/Package/RomFS.swift \
         App/Sources/Backend/Package/RomFSExtractor.swift \
         App/Tests/NCADecryptorTests.swift \
         App/Tests/AESXTSKnownAnswerTests.swift \
         App/Tests/PFS0Tests.swift \
         App/Tests/PackageIntegrityTests.swift \
         App/Tests/RomFSTests.swift \
         App/Tests/ExeFSExtractorTests.swift \
         App/Tests/Fixtures/SyntheticPackage.swift \
         App/Tests/Fixtures/SyntheticRomFS.swift \
         App/Sources/Views/RootView.swift \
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
    if ($0 ~ /"/) next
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
echo "The app must not claim an IPA it did not produce"
if grep -rn 'outputPath = ' App/Sources/Model/AppModel.swift >/dev/null; then
  bad "something assigns outputPath; nothing writes an IPA yet"
else
  ok "no stage claims an output file"
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "All source checks passed."
else
  echo "Source checks failed."
fi
exit "$fail"
