#!/usr/bin/env bash
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; T="${TMPDIR:-/tmp}"; T="${T%/}"
bash "$(dirname "$0")/gatetest.sh" >/dev/null   # builds the repo with features A, B
export SPEC2PR_HOME=$T/spec2pr-guardtest3; rm -rf $SPEC2PR_HOME
R=$T/spec2pr-gatetest/repo; W=$R/.ff-worktrees/B
jq '.active=true' $R/.agent-state/B.json > $T/x && mv $T/x $R/.agent-state/B.json
G=$ROOT/scripts/lease-guard.sh; L="python3 $ROOT/scripts/lease.py"; E=$T/gerr
check(){ printf '%-58s want=%s ' "$1" "$4"; jq -n --arg t "$2" --arg c "$3" --arg d "${5:-$W}" '{tool_name:$t,tool_input:{command:$c},cwd:$d,session_id:""}' | $G >/dev/null 2>$E; c=$?; [ "$c" = "$4" ] && r=ok || r=WRONG; echo "got=$c $r"; }
check "gradle in feature worktree -> block" Bash "./gradlew :app:assembleDebug" 2
sed -n '4p' $E
check "cd worktree && gradlew from main checkout -> block" Bash "cd $W && ./gradlew test" 2 $R
check "gradle through lease.py -> allow" Bash "python3 x/lease.py run gradle --key B -- ./gradlew test" 0
check "gradlew --stop -> allow" Bash "./gradlew --stop" 0
check "gradle outside any feature -> allow" Bash "./gradlew build" 0 /tmp
check "git log mentioning gradle file -> allow" Bash "git log -- build.gradle.kts" 0
check "adb devices (read only) -> allow" Bash "adb devices" 0
check "adb screencap -> allow" Bash "adb exec-out screencap -p > a.png" 0
check "adb -s emu install -> block" Bash "adb -s emulator-5554 install app.apk" 2
check "adb shell input tap -> block" Bash "adb shell input tap 10 20" 2
check "maestro test -> block" Bash "MAESTRO_CLI_NO_ANALYTICS=1 maestro --device emulator-5554 test flow.yaml" 2
check "maestro hierarchy -> allow" Bash "maestro --device emulator-5554 hierarchy" 0
check "xcodebuild -list -> allow" Bash "xcodebuild -list" 0
check "simctl boot -> block" Bash "xcrun simctl boot 'iPhone 16'" 2
check "cp_build_and_deploy -> block" mcp__composeproof__cp_build_and_deploy "" 2
check "cp_take_device_screenshot -> allow" mcp__composeproof__cp_take_device_screenshot "" 0
$L acquire device:emulator-5554 --key B 2>/dev/null
check "B holds emulator: adb install -> allow" Bash "adb -s emulator-5554 install app.apk" 0
check "B holds emulator: maestro test -> allow" Bash "maestro --device emulator-5554 test f.yaml" 0
check "A (other feature) adb install -> block" Bash "adb -s emulator-5554 install app.apk" 2 $R/.ff-worktrees/A
$L acquire gradle --key B 2>/dev/null
check "B holds gradle+device: cp_build_and_deploy -> allow" mcp__composeproof__cp_build_and_deploy "" 0
