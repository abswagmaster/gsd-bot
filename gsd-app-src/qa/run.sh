#!/bin/bash
# Runs the real sync code as several people against a fake server.
# Usage: run.sh daily.json   (an export of notebooks/Daily from Firebase; keep it out of git)
set -e
DATA="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")"; OUT=$(mktemp -d)
swiftc -parse-as-library -O -o "$OUT/core" core_test.swift ../SyncCore.swift
swiftc -parse-as-library -swift-version 5 -D GSD_TEST -o "$OUT/sim" sim.swift ../*Sync*.swift ../GSD.swift -framework Carbon
"$OUT/core" "$DATA" > "$OUT/core.txt" && echo "merge rules: ok" || { cat "$OUT/core.txt"; exit 1; }
port=8800; set +e
for s in typing chaos chaos chaos rollover gap offline opening notebooks outdated editor; do
  port=$((port + 1))
  ( python3 server.py $port & k=$!; sleep 1
    GSD_DB_URL=http://127.0.0.1:$port "$OUT/sim" $s "$DATA" > "$OUT/$port-$s.txt" 2>&1; kill $k ) 2>/dev/null &
done
wait; grep -h "^  ok\|^  FAIL" "$OUT"/*-*.txt; ! grep -q "^  FAIL" "$OUT"/*-*.txt
