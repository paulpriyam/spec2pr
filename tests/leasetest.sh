#!/usr/bin/env bash
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; T="${TMPDIR:-/tmp}"; T="${T%/}"
export SPEC2PR_HOME=$T/spec2pr-leasetest; rm -rf $SPEC2PR_HOME; mkdir -p $SPEC2PR_HOME
L="python3 $ROOT/scripts/lease.py"; O=$SPEC2PR_HOME/out.txt; : > $O
( $L run gradle --key A -- sh -c "echo A-start >> $O; sleep 5; echo A-end >> $O" ) 2>/dev/null &
sleep 1
( $L run gradle --key B -- sh -c "echo B-start >> $O; sleep 1; echo B-end >> $O" ) 2>>$O.err &
sleep 0.5
( $L run gradle --key C -- sh -c "echo C-start >> $O; sleep 1; echo C-end >> $O" ) 2>/dev/null &
sleep 0.5; $L status; $L bump gradle C; $L status
wait; echo "--- order:"; tr '\n' ' ' < $O; echo; echo "--- B was told:"; head -2 $O.err
echo "=== crash: holder killed"
: > $O; $L run gradle --key A -- sleep 30 2>/dev/null & sleep 1
( $L run gradle --key B -- sh -c "echo B-ran >> $O" ) 2>/dev/null & sleep 1; pkill -9 -f "lease.py run gradle --key A"; sleep 4; cat $O; pkill -f "sleep 30"
echo "=== acquire + run inside it"
$L acquire device:emulator-5554 --key A --what "app check"; $L run device:emulator-5554 --key A -- echo "A runs inside its own lease"
$L holds device:android --key A && echo "A holds a device"; $L holds device:x --key B || echo "B holds none"
echo "=== timeout keeps place"; $L run device:emulator-5554 --key B --max-wait 3 -- true; echo "exit=$?"; $L status
$L release device:emulator-5554 --key A; $L run device:emulator-5554 --key B --max-wait 5 -- echo "B got device after release"
echo "=== force-release"; $L acquire xcode --key Z 2>/dev/null; $L force-release xcode; $L status
