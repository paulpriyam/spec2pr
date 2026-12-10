#!/usr/bin/env bash
# PreToolUse guard (Bash and ComposeProof tools). While a feature pipeline is active, Gradle and
# xcodebuild must run through the shared queue (scripts/lease.py) and commands that drive a phone,
# emulator or simulator need this feature to hold that device. Other features may be using them:
# two Gradle builds at once run this laptop out of memory, and two features tapping one emulator
# break each other's app checks. Outside a pipeline it does nothing. Exit 2 = block, stderr goes to Claude.
# Set SPEC2PR_LEASES=off to turn it off.
. "$(dirname "$0")/lib.sh"
[ "${SPEC2PR_LEASES:-on}" = "off" ] && exit 0
input=$(cat)
tool=$(jq -r '.tool_name // ""' <<<"$input")
cwd=$(jq -r '.cwd // "."' <<<"$input")
sid=$(jq -r '.session_id // ""' <<<"$input")
cmd=$(jq -r '.tool_input.command // ""' <<<"$input")
LEASE="$(cd "$(dirname "$0")" && pwd)/lease.py"   # executable; one word, so it pastes into any shell

need=""      # gradle | xcode | device
device=""
if [ "$tool" = "Bash" ]; then
  grep -q 'lease\.py' <<<"$cmd" && exit 0
  b='(^|[;&|(`[:space:]])'
  if grep -Eq "${b}([^[:space:];&|]*/)?gradlew?([[:space:]]|$)" <<<"$cmd" &&
     ! grep -Eq "gradlew?[[:space:]]+(--stop|--status|--version|-v)([[:space:]]|$)" <<<"$cmd"; then
    need=gradle
  elif grep -Eq "${b}xcodebuild([[:space:]]|$)" <<<"$cmd" &&
       ! grep -Eq "xcodebuild[[:space:]]+(-list|-version|-showsdks|-showdestinations|-showBuildSettings)" <<<"$cmd"; then
    need=xcode
  elif grep -Eq "${b}adb([[:space:]]+-[sStH][[:space:]]+[^[:space:]]+|[[:space:]]+-[de])*[[:space:]]+(install|install-multiple|uninstall|emu|reboot|root|shell[[:space:]]+(input|am|pm|monkey|cmd|svc|settings[[:space:]]+put))" <<<"$cmd"; then
    need=device; device=$(grep -oE 'adb[[:space:]]+-s[[:space:]]+[^[:space:]]+' <<<"$cmd" | head -1 | awk '{print $3}')
    device="device:${device:-android}"
  elif grep -Eq "${b}maestro([[:space:]]+--[a-z-]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+(test|record|studio)([[:space:]]|$)" <<<"$cmd"; then
    need=device; device=$(grep -oE -- '--(device|udid)[= ][^[:space:]]+' <<<"$cmd" | head -1 | sed -E 's/--(device|udid)[= ]//')
    device="device:${device:-android}"
  elif grep -Eq "${b}emulator[[:space:]]+(-avd|@)" <<<"$cmd"; then
    need=device; device="device:android"
  elif grep -Eq "${b}xcrun[[:space:]]+simctl[[:space:]]+(boot|install|launch|terminate|uninstall|openurl|push|privacy)" <<<"$cmd"; then
    need=device; device="device:ios"
  fi
else
  case "$tool" in
    mcp__composeproof__cp_build_and_deploy) need=gradle ;;
    mcp__composeproof__cp_device_interact|mcp__composeproof__cp_run_flow|mcp__composeproof__cp_execute_deeplink|\
    mcp__composeproof__cp_simulate_process_death|mcp__composeproof__cp_read_otp)
      need=device; device="device:android" ;;
  esac
fi
[ -n "$need" ] || exit 0

root=$(ff_root "$cwd")
key=$(ff_key "$root" "$cwd" "$sid" "${cmd:-}")
[ -n "$key" ] || exit 0

case "$need" in
  gradle|xcode)
    if [ "$tool" = "Bash" ]; then $LEASE holds "$need" --key "$key" && exit 0
    else $LEASE holds gradle --key "$key" && $LEASE holds device:android --key "$key" && exit 0; fi
    if [ "$tool" = "Bash" ]; then
      cat >&2 <<MSG
spec2pr: other features on this laptop share $need, one build at a time. Run it through the queue
instead (it waits its turn, tells you who is ahead, then runs your command unchanged):

  $LEASE run $need --key $key --what "<one line: what this build is for>" -- bash -c $(printf %q "$cmd")

Give the Bash call a 10-minute timeout: it waits at most 100s, leaving the rest for the build. If it
exits 75 it is still waiting (your place is kept for 3 minutes): run the same command again.
MSG
    else
      cat >&2 <<MSG
spec2pr: other features on this laptop share Gradle and the device. Before this tool, take both:
  $LEASE acquire gradle --key $key --ttl 15 --what "build and deploy"   (re-run if it exits 75: still waiting)
  $LEASE acquire device:android --key $key --ttl 15 --what "build and deploy"
then call the tool again, and release both right after it returns:
  $LEASE release gradle --key $key ; $LEASE release device:android --key $key
MSG
    fi
    exit 2 ;;
  device)
    $LEASE holds "$device" --key "$key" && exit 0
    cat >&2 <<MSG
spec2pr: another feature may be driving this phone/emulator/simulator. Hold it for your whole check
first (it waits its turn and tells you who is using it):

  $LEASE acquire $device --key $key --what "<what you are checking>"

(exit 75 = still waiting, run it again). Then run your commands as usual, and when you are finished
with the device - including on failure - release it so the next feature can go:

  $LEASE release $device --key $key

A held device expires after 30 minutes; for a longer session renew it: $LEASE renew $device --key $key
MSG
    exit 2 ;;
esac
