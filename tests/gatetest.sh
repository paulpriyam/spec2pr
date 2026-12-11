#!/usr/bin/env bash
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; T="${TMPDIR:-/tmp}"; T="${T%/}"
S=$T/spec2pr-gatetest; rm -rf $S; mkdir -p $S && cd $S && git init -q -b main repo && cd repo && git commit -q --allow-empty -m init && mkdir -p .agent-state/sessions
git worktree add -q -b ff/A .ff-worktrees/A && git worktree add -q -b ff/B .ff-worktrees/B && git branch mywork
echo '{"ticket":"A","active":true,"phase":"implement","branch":"ff/A","verdicts":{"guardian":null,"tester":null,"reviewer":null}}' > .agent-state/A.json
echo '{"ticket":"B","active":true,"phase":"pr","branch":"ff/B","verdicts":{"guardian":"PASS","tester":"PASS","reviewer":"PASS","verifier":"PASS"}}' > .agent-state/B.json; echo A > .agent-state/current
G=$ROOT/scripts/gate.sh; R=$S/repo; E=$S/err
check(){ printf '%-52s want=%s ' "$1" "$5"; jq -n --arg c "$2" --arg d "$3" --arg s "${4:-}" '{tool_input:{command:$c},cwd:$d,session_id:$s}' | $G >/dev/null 2>$E; c=$?; [ "$c" = "$5" ] && r=ok || r=WRONG; echo "got=$c $r $(head -c 70 $E)"; }
check "B pushes from its worktree (A is current)" "git push -u origin ff/B" "$R/.ff-worktrees/B" "" 0
check "B via git -C from main checkout" "git -C $R/.ff-worktrees/B push" "$R" "" 0
check "B via cd into worktree" "cd $R/.ff-worktrees/B && git push" "$R" "" 0
check "A not ready -> block" "git push" "$R/.ff-worktrees/A" "" 2
check "main, two active, no session -> allow" "git push" "$R" "" 0
echo A > $R/.agent-state/sessions/sidA
check "session mapped to A -> block" "git commit -m x" "$R" "sidA" 2
check "session mapped to A, pushes B's tree -> allow" "git -C $R/.ff-worktrees/B push" "$R" "sidA" 0
jq '.active=false' $R/.agent-state/B.json > $S/x && mv $S/x $R/.agent-state/B.json
git -C $R checkout -q mywork
check "only A active, own branch mywork -> allow" "git push" "$R" "" 0
git -C $R checkout -q main; jq '.branch=null' $R/.agent-state/A.json > $S/x && mv $S/x $R/.agent-state/A.json
check "only A active, HERE mode -> block" "git push" "$R" "" 2
git -C $R checkout -q mywork; jq '.branch="mywork"' $R/.agent-state/A.json > $S/x && mv $S/x $R/.agent-state/A.json; rm $R/.agent-state/current
check "adopt: state.branch=mywork, no current -> block" "git commit -m y" "$R" "" 2
