#!/usr/bin/env bats
# Tests for the git core.sshCommand wrapper, using a fake ssh that records what it saw.

load fixtures

bats_require_minimum_version 1.5.0

readonly AGENT_EXIT_WAIT_TENTHS=20

setup() {
   setup_test_env
   export KPSECRET_SSH="$BATS_TEST_DIRNAME/../bin/kpsecret-ssh"
   export PROBE="$BATS_TEST_TMPDIR/probe"
   export KPSECRET_SSH_BIN="$BATS_TEST_TMPDIR/fake-ssh"
   cat >"$KPSECRET_SSH_BIN" <<'EOF'
#!/bin/sh
{ echo "pid=$SSH_AGENT_PID"; echo "sock=$SSH_AUTH_SOCK"; ssh-add -l; } >"$PROBE" 2>&1
echo "args: $*"
cat
exit "${FAKE_SSH_STATUS:-0}"
EOF
   chmod +x "$KPSECRET_SSH_BIN"
}

probe_value() {
   sed -n "s/^$1=//p" "$PROBE"
}

agent_has_exited() {
   local pid=$1 tries=0
   while kill -0 "$pid" 2>/dev/null; do
      tries=$((tries + 1))
      [ "$tries" -le "$AGENT_EXIT_WAIT_TENTHS" ] || return 1
      sleep 0.1
   done
}

@test "ssh args and the protocol stream pass through untouched" {
   run --separate-stderr timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" ssh/enc id_ed25519 \
      git@github.com "git-receive-pack 'me/repo.git'" <<<'0000pkt-line' 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   [ "$output" = "args: git@github.com git-receive-pack 'me/repo.git'
0000pkt-line" ]
}

@test "ssh sees the key only through a throwaway agent that is killed afterwards" {
   local outer_sock=$SSH_AUTH_SOCK
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" ssh/enc id_ed25519 host true \
      </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   grep -qF "$(fingerprint_of "$FIX/enc_key")" "$PROBE"
   [ "$(probe_value sock)" != "$outer_sock" ]
   agent_has_exited "$(probe_value pid)"
   [ ! -e "$(probe_value sock)" ]
   run ssh-add -l
   [[ "$output" == *"no identities"* ]]
   assert_no_temp_leftovers
}

@test "unencrypted keys work too" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" ssh/plain id_ed25519 host true \
      </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   grep -qF "$(fingerprint_of "$FIX/plain_key")" "$PROBE"
}

@test "ssh exit status is propagated" {
   FAKE_SSH_STATUS=7 run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" ssh/enc id_ed25519 host \
      </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 7 ]
   assert_no_temp_leftovers
}

@test "wrong master password fails before ssh runs" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" ssh/enc id_ed25519 host \
      </dev/null 5<"$WRONG_PW_FILE"
   [ "$status" -eq 1 ]
   [[ "$output" == *"could not load 'ssh/enc/id_ed25519'"* ]]
   [ ! -e "$PROBE" ]
   assert_no_temp_leftovers
}

@test "too few arguments is a usage error" {
   run "$KPSECRET_SSH" ssh/enc id_ed25519
   [ "$status" -eq 64 ]
}
