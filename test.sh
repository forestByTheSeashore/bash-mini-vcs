#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VCS="$SCRIPT_DIR/vcs.sh"
TESTS=0
FAILS=0

run_test() {
    local desc="$1"
    shift
    TESTS=$((TESTS + 1))
    if ( set +e; "$@" ); then
        printf '[PASS] %s\n' "$desc"
    else
        local status=$?
        printf '[FAIL] %s (exit %s)\n' "$desc" "$status"
        FAILS=$((FAILS + 1))
    fi
}

run_expect_fail() {
    local desc="$1" expected="$2"
    shift 2
    TESTS=$((TESTS + 1))
    if ( set +e; "$@" ); then
        printf '[FAIL] %s (unexpected success)\n' "$desc"
        FAILS=$((FAILS + 1))
    else
        local status=$?
        if [ "$status" -eq "$expected" ]; then
            printf '[PASS] %s\n' "$desc"
        else
            printf '[FAIL] %s (expected %s got %s)\n' "$desc" "$expected" "$status"
            FAILS=$((FAILS + 1))
        fi
    fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"

echo "hello" > hello.txt
run_test "init repo" "$VCS" init proj
run_test "list repos includes proj" bash -c '"$0" list-repos | grep -q "^proj$"' "$VCS"
run_test "add initial file" "$VCS" -r proj add hello.txt
run_test "add writer1" "$VCS" -r proj auth add-user writer1 writer
run_test "add writer2" "$VCS" -r proj auth add-user writer2 writer
run_test "add reader" "$VCS" -r proj auth add-user reader1 reader

run_test "writer1 checkout" env VCS_FAKE_USER=writer1 "$VCS" -r proj checkout hello.txt
run_expect_fail "reader cannot checkout" 3 env VCS_FAKE_USER=reader1 "$VCS" -r proj checkout hello.txt
run_expect_fail "writer2 blocked by lock" 4 env VCS_FAKE_USER=writer2 "$VCS" -r proj checkout hello.txt

echo "world" >> hello.txt
run_test "writer1 checkin" env VCS_FAKE_USER=writer1 "$VCS" -r proj checkin hello.txt -m "first update"
run_test "writer1 checkout again" env VCS_FAKE_USER=writer1 "$VCS" -r proj checkout hello.txt
echo "v2" >> hello.txt
run_test "writer1 second checkin" env VCS_FAKE_USER=writer1 "$VCS" -r proj checkin hello.txt -m "second update"

FILE_LOG="$TMP/.vcs/repos/proj/meta/hello.txt.log"
OBJ_FIRST="$(awk '$3 == "checkin" {print $5; exit}' "$FILE_LOG")"
run_test "history includes latest object" bash -c '"$0" -r proj history hello.txt | grep -q "$1"' "$VCS" "$OBJ_FIRST"
run_test "revert to first object" env VCS_FAKE_USER=writer1 "$VCS" -r proj revert hello.txt "$OBJ_FIRST"
run_test "revert cleared later text" bash -c '! grep -q "v2" hello.txt'

run_test "status reports file" bash -c '"$0" -r proj status | grep -q "hello.txt"' "$VCS"
run_test "log filter works" bash -c '"$0" -r proj log --file hello.txt --since "1970-01-01" >/dev/null' "$VCS"

run_test "writer1 checkout for lock" env VCS_FAKE_USER=writer1 "$VCS" -r proj checkout hello.txt
run_expect_fail "writer2 cannot unlock" 4 env VCS_FAKE_USER=writer2 "$VCS" -r proj unlock hello.txt
run_test "admin force unlock" "$VCS" -r proj force-unlock hello.txt

mkdir -p src
echo "component" > src/app.txt
run_test "add nested file" "$VCS" -r proj add src/app.txt
run_test "writer2 checkout nested" env VCS_FAKE_USER=writer2 "$VCS" -r proj checkout src/app.txt
echo "delta" >> src/app.txt
run_test "writer2 checkin nested" env VCS_FAKE_USER=writer2 "$VCS" -r proj checkin src/app.txt -m "nested change"

run_test "release creation" "$VCS" -r proj release create v1
RELEASE_FILE="$TMP/.vcs/repos/proj/releases/v1.tar.gz"
run_test "release archive exists" test -f "$RELEASE_FILE"
run_test "release extract works" bash -c 'rm -rf extracted && mkdir extracted && "$0" -r proj release extract v1 extracted && grep -q "component" extracted/src/app.txt' "$VCS"
run_test "release ls contains tag" bash -c '"$0" -r proj release ls | grep -q "v1"' "$VCS"

run_test "build success" "$VCS" -r proj build --cmd "printf 'ok\n'"
run_expect_fail "build failure" 7 "$VCS" -r proj build --cmd "exit 7"
run_test "build log captured failure" bash -c 'grep -q "exit 7" .vcs/repos/proj/meta/build.log'

run_test "status --long" bash -c '"$0" -r proj status --long >/dev/null' "$VCS"

if [ "$FAILS" -eq 0 ]; then
    printf 'PASS: %s tests\n' "$TESTS"
    exit 0
else
    printf 'FAIL: %s of %s tests failed\n' "$FAILS" "$TESTS"
    exit 1
fi
