#!/usr/bin/env bash
# The check of a package but for whose signature it has, on the unsigned app; then what its window shows.
set -uo pipefail
w=$(mktemp -d) d=apps/prism/package/mac red=0; mkdir -p "$w/s" out
tar -xf CYFR.app.tar -C "$w/s"; ln -s /Applications "$w/s/Applications"; codesign --force -s - --options runtime "$w/s/CYFR.app"
hdiutil create -quiet -volname CYFR -srcfolder "$w/s" "$w/x.dmg"
grep -vF -e '-R "$signer" "$image"' -e 'validate -q "$image"' -e '--type open' -e '-R "$signer" "$app"' -e 'validate -q "$app"' -e '--type execute' -e '-R "$signer" "$file"' -e 'has no timestamp' $d/check.sh >$d/own.sh
echo "cut: $(( $(wc -l <$d/check.sh) - $(wc -l <$d/own.sh) )) of 8"
bash $d/own.sh "$w/x.dmg" AAAAAAAAAA || { echo "BAD: the check refuses it"; red=1; }
rm -rf ~/Library/"Application Support"/run.cyfr.app
ditto "$w/s/CYFR.app" /Applications/CYFR.app
/Applications/CYFR.app/Contents/MacOS/prism >out/said.txt 2>&1 & sleep 12
pip3 install -q --break-system-packages pyobjc-framework-Quartz 2>/dev/null
python3 - <<'PY' | tee out/windows.txt
import Quartz
for w in Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly, 0):
    if w.get("kCGWindowOwnerName") in ("CYFR", "prism"): print(w["kCGWindowOwnerName"], w.get("kCGWindowName"), dict(w["kCGWindowBounds"]))
PY
cat >"$w/e.swift" <<'SWIFT'
import CryptoKit
print("enclave", SecureEnclave.isAvailable)
if SecureEnclave.isAvailable { do { _ = try SecureEnclave.P256.KeyAgreement.PrivateKey(); print("a key was made") } catch { print("no key:", error) } }
SWIFT
swift "$w/e.swift" 2>&1 | tail -2 | tee out/enclave.txt
key() { osascript -e "tell application \"System Events\" to key code $1" 2>&1; }
shot() { screencapture -x "out/$1.png"; }
tree() { osascript -e 'tell application "System Events" to get {name, value of static texts of entire contents of windows} of (every process whose visible is true)' >"out/$1.txt" 2>&1; }
shot 1-open
osascript -e 'tell application "System Events" to tell (first process whose bundle identifier is "run.cyfr.app") to set frontmost to true' 2>&1
for _ in 1 2 3; do key 48; sleep 0.4; done
key 36; sleep 3; shot 2-pressed
sleep 5; shot 3-later
key 36; sleep 8; shot 4-went-on; tree 4
key 53; sleep 2; shot 5-escaped
osascript -e 'tell application "System Events" to keystroke "w" using command down' 2>&1; sleep 3; shot 6-closed
ls -lR ~/Library/"Application Support"/run.cyfr.app 2>&1 | tee out/kept.txt
pgrep -fl CYFR.app/Contents/MacOS || { echo "BAD: it ended"; red=1; }
tail -30 out/said.txt; log show --last 3m --predicate 'process == "prism"' --style compact 2>/dev/null | grep -iE "enclave|error|denied|authentic" | tail -20 | tee out/log.txt; exit $red
