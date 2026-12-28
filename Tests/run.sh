#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 Tests/check_schema.py
build_dir=$(mktemp -d)
cp -R VoiceMinutes/*.lproj "$build_dir/"
sed '/^@main$/d' VoiceMinutes/App/VoiceMinutesApp.swift > "$build_dir/VoiceMinutesApp.swift"
sources=("$build_dir/VoiceMinutesApp.swift")
while IFS= read -r -d '' file; do
    sources+=("$file")
done < <(find VoiceMinutes -name '*.swift' ! -name VoiceMinutesApp.swift -print0)
for test in Tests/LibraryDatabaseTests.swift Tests/PlaybackIntegration.swift; do
    swiftc -whole-module-optimization -parse-as-library -default-isolation MainActor "${sources[@]}" "$test" -o "$build_dir/check"
    "$build_dir/check"
done
