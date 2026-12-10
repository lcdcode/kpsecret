#!/usr/bin/env bats
# Tests for the ssh wrapper, using a fake ssh that records what it saw.

load fixtures

bats_require_minimum_version 1.5.0

readonly AGENT_EXIT_WAIT_TENTHS=20

setup() {
   setup_test_env
   # Per-test copy, so tests that edit the host map can't affect each other.
   cp "$MAIN_DB" "$BATS_TEST_TMPDIR/vault.kdbx"
   export KPSECRET_DB="$BATS_TEST_TMPDIR/vault.kdbx"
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

set_vault_map() {
   printf '%s\n' "$MASTER_PW" \
      | keepassxc-cli edit -q --notes "$1" -- "$KPSECRET_DB" ssh/hosts
}

kssh() {
   # Runs the wrapper with the correct master password on fd 5 and no stdin.
   timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" "$@" </dev/null 5<"$MASTER_PW_FILE"
}

assert_probe_saw_key() {
   grep -qF "$(fingerprint_of "$1")" "$PROBE"
}

assert_plain_ssh_ran() {
   # Fallback: ssh ran against the caller's own agent, and nothing was left behind.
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
   run kssh ssh/enc id_ed25519 host true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/enc_key"
   [ "$(probe_value sock)" != "$outer_sock" ]
   agent_has_exited "$(probe_value pid)"
   [ ! -e "$(probe_value sock)" ]
   run ssh-add -l
   [[ "$output" == *"no identities"* ]]
   assert_no_temp_leftovers
}

@test "unencrypted keys work too" {
   run kssh ssh/plain id_ed25519 host true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
}

@test "ssh exit status is propagated" {
   FAKE_SSH_STATUS=7 run kssh ssh/enc id_ed25519 host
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

@test "by-host picks the key the vault map assigns to each host" {
   run kssh --by-host -o SendEnv=GIT_PROTOCOL git@github.test "git-upload-pack 'a.git'"
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/enc_key"
   run kssh --by-host -p 2222 git@gitlab.test "git-upload-pack 'a.git'"
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
   [[ "$output" == *"args: -p 2222 git@gitlab.test git-upload-pack 'a.git'"* ]]
}

@test "by-host matches the resolved HostName, case-insensitively" {
   run kssh --by-host -o HostName=GitLab.TEST some-alias true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
}

@test "by-host glob patterns match hostnames case-insensitively" {
   run kssh --by-host root@Web1.Lab.Test true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
}

@test "by-host glob patterns match IP addresses" {
   run kssh --by-host -p 2222 root@10.9.8.77 true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/enc_key"
}

@test "by-host first matching line wins" {
   run kssh --by-host special.lab.test true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/enc_key"
}

@test "by-host matches the host as typed when its HostName is unmapped" {
   run kssh --by-host -o HostName=203.0.113.9 MyAlias true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
}

@test "by-host falls back to plain ssh with the caller's agent for unmatched hosts" {
   run kssh --by-host git@example.test true
   [ "$status" -eq 0 ]
   [[ "$output" == *"no vault key matches this host; using plain ssh"* ]]
   [[ "$output" == *"args: git@example.test true"* ]]
   assert_plain_ssh_ran
}

@test "by-host globs do not match near-misses" {
   run kssh --by-host 10.9.80.1 true
   [ "$status" -eq 0 ]
   assert_plain_ssh_ran
   run kssh --by-host lab.test.evil.example true
   [ "$status" -eq 0 ]
   assert_plain_ssh_ran
}

@test "by-host globs are not expanded against the filesystem" {
   set_vault_map '*  ssh/plain  id_ed25519'
   touch "$BATS_TEST_TMPDIR/decoy-file"
   cd "$BATS_TEST_TMPDIR"
   run kssh --by-host anything.example true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
}

@test "by-host reports malformed map lines with the entry and line number" {
   set_vault_map "$(printf '# ok\ngithub.test ssh/enc')"
   run kssh --by-host git@github.test true
   [ "$status" -eq 1 ]
   [[ "$output" == *"ssh/hosts:2: expected 'pattern entry attachment'"* ]]
   [ ! -e "$PROBE" ]
   assert_no_temp_leftovers
}

@test "by-host fails clearly when the vault has no map entry" {
   printf '%s\n' "$MASTER_PW" | keepassxc-cli rm -q -- "$KPSECRET_DB" ssh/hosts
   run kssh --by-host git@github.test true
   [ "$status" -eq 1 ]
   [[ "$output" == *"cannot read the host map (Notes of entry 'ssh/hosts')"* ]]
   [ ! -e "$PROBE" ]
}

@test "by-host honours KPSECRET_SSH_MAP_ENTRY" {
   printf '%s\n' "$MASTER_PW" \
      | keepassxc-cli add -q --notes 'github.test ssh/plain id_ed25519' -- "$KPSECRET_DB" alt-map
   KPSECRET_SSH_MAP_ENTRY=alt-map run kssh --by-host git@github.test true
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
}

@test "by-host with a wrong master password fails before ssh runs" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" --by-host git@github.test true \
      </dev/null 5<"$WRONG_PW_FILE"
   [ "$status" -eq 1 ]
   [ ! -e "$PROBE" ]
   assert_no_temp_leftovers
}

@test "kpsecret-ssh-by-host is by-host mode without extra arguments, even via symlink" {
   local link_dir="$BATS_TEST_TMPDIR/links"
   mkdir -p "$link_dir"
   ln -s "$BATS_TEST_DIRNAME/../bin/kpsecret-ssh-by-host" "$link_dir/kpsecret-ssh-by-host"
   # sftp passes "-oPort N" as one argument
   run timeout "$HANG_TIMEOUT_S" "$link_dir/kpsecret-ssh-by-host" '-oPort 2222' -s -- \
      gitlab.test sftp </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/plain_key"
   [[ "$output" == *"args: -oPort 2222 -s -- gitlab.test sftp"* ]]
}

@test "a restrictive caller umask (0177, as ssh-copy-id sets) still works and cleans up" {
   run sh -c 'umask 0177; exec "$@"' sh timeout "$HANG_TIMEOUT_S" "$KPSECRET_SSH" \
      ssh/enc id_ed25519 host true </dev/null 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   assert_probe_saw_key "$FIX/enc_key"
   assert_no_temp_leftovers
}
