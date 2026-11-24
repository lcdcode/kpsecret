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
   export KPSECRET_SSH_MAP="$BATS_TEST_TMPDIR/ssh-hosts"
   cat >"$KPSECRET_SSH_MAP" <<'EOF'
# hostname     entry       attachment

github.test    ssh/enc     id_ed25519
  gitlab.test  ssh/plain   id_ed25519
EOF
}

assert_probe_saw_key() {
   grep -qF "$(fingerprint_of "$1")" "$PROBE"
}

assert_plain_ssh_ran() {
   # Passthrough: ssh ran against the caller's own agent, and no throwaway agent was made.
   [ "$(probe_value sock)" = "$SSH_AUTH_SOCK" ]
   assert_no_temp_leftovers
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

@test "variant probe (-G) runs plain ssh without prompting" {
   run "$KPSECRET_SSH" ssh/enc id_ed25519 -G -o SendEnv=GIT_PROTOCOL git@github.test </dev/null
   [ "$status" -eq 0 ]
   [[ "$output" == *"args: -G -o SendEnv=GIT_PROTOCOL git@github.test"* ]]
   assert_plain_ssh_ran
   run "$KPSECRET_SSH" --by-host -G git@github.test </dev/null
   [ "$status" -eq 0 ]
   assert_plain_ssh_ran
}

@test "by-host picks the key mapped to each host" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" --by-host -o SendEnv=GIT_PROTOCOL \
      git@github.test "git-upload-pack 'a.git'" </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/enc_key"
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" --by-host -p 2222 \
      git@gitlab.test "git-upload-pack 'a.git'" </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
   [[ "$output" == *"args: -p 2222 git@gitlab.test git-upload-pack 'a.git'"* ]]
}

@test "by-host matches the resolved HostName, case-insensitively" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" --by-host -o HostName=GitLab.TEST \
      some-alias true </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
}

@test "by-host runs plain ssh for unmapped hosts without prompting" {
   run "$KPSECRET_SSH" --by-host git@example.test true </dev/null
   [ "$status" -eq 0 ]
   [[ "$output" == *"args: git@example.test true"* ]]
   assert_plain_ssh_ran
}

@test "by-host reports malformed map lines with file and line number" {
   printf 'github.test ssh/enc\n' >"$KPSECRET_SSH_MAP"
   run "$KPSECRET_SSH" --by-host git@github.test true </dev/null
   [ "$status" -eq 1 ]
   [[ "$output" == *"$KPSECRET_SSH_MAP:1: expected"* ]]
}

@test "by-host fails clearly when the map is missing" {
   rm "$KPSECRET_SSH_MAP"
   run "$KPSECRET_SSH" --by-host git@github.test true </dev/null
   [ "$status" -eq 1 ]
   [[ "$output" == *"host map not found: $KPSECRET_SSH_MAP"* ]]
}

@test "by-host distinguishes an unreadable map from a missing one" {
   chmod 000 "$KPSECRET_SSH_MAP"
   [ ! -r "$KPSECRET_SSH_MAP" ] || skip "running as a user who can read mode-000 files"
   run "$KPSECRET_SSH" --by-host git@github.test true </dev/null
   [ "$status" -eq 1 ]
   [[ "$output" == *"host map not readable: $KPSECRET_SSH_MAP (check its permissions)"* ]]
}

@test "by-host with a map line lacking a trailing newline still matches" {
   printf 'gitlab.test ssh/plain id_ed25519' >"$KPSECRET_SSH_MAP"
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" --by-host git@gitlab.test true \
      </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
}
