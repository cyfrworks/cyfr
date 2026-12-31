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
screencapture -x out/open.png
# The first button of the window, by what the system reads of it, and pressed.
osascript -e 'tell application "System Events" to tell (first process whose bundle identifier is "run.cyfr.app") to get entire contents of window 1' >out/tree.txt 2>&1
osascript -e 'tell application "System Events" to tell (first process whose bundle identifier is "run.cyfr.app") to set frontmost to true' 2>&1
for _ in 1 2 3; do osascript -e 'tell application "System Events" to key code 48' 2>&1; sleep 0.4; done
osascript -e 'tell application "System Events" to key code 36' 2>&1; sleep 4; screencapture -x out/pressed.png
pgrep -fl CYFR.app/Contents/MacOS || { echo "BAD: it ended"; red=1; }
tail -20 out/said.txt; head -c 1500 out/tree.txt; exit $red
