#!/usr/bin/env bats
# Integration tests: real keepassxc-cli, ssh-keygen, ssh-agent; throwaway databases.

load fixtures

setup() {
   setup_test_env
}

@test "get prints the Password attribute by default" {
   run kps get web/token
   [ "$status" -eq 0 ]
   [ "$output" = "$TOKEN" ]
}

@test "get prints a named attribute" {
   run kps get web/token UserName
   [ "$status" -eq 0 ]
   [ "$output" = alice ]
}

@test "get handles entry names starting with a dash" {
   run kps get -dash
   [ "$status" -eq 0 ]
   [ "$output" = 'dash value' ]
}

@test "get rejects an attribute that looks like an option" {
   run kps get web/token -s
   [ "$status" -eq 64 ]
   [[ "$output" == *"attribute must not start with '-'"* ]]
}

@test "get works with a key file database" {
   export KPSECRET_DB="$KEYED_DB" KPSECRET_KEYFILE="$KEY_FILE"
   run "$KPSECRET" get api 5<"$KEYED_PW_FILE"
   [ "$status" -eq 0 ]
   [ "$output" = 'keyed secret' ]
}

@test "key file database fails without the key file" {
   export KPSECRET_DB="$KEYED_DB"
   run "$KPSECRET" get api 5<"$KEYED_PW_FILE"
   [ "$status" -eq 1 ]
}

@test "wrong master password fails with keepassxc error and db path" {
   run "$KPSECRET" get web/token 5<"$WRONG_PW_FILE"
   [ "$status" -eq 1 ]
   [[ "$output" == *"Invalid credentials"* ]]
   [[ "$output" == *"$MAIN_DB"* ]]
   [[ "$output" != *"Enter password to unlock"* ]]
   assert_no_temp_leftovers
}

@test "missing entry fails and names the entry" {
   run kps get web/nope
   [ "$status" -eq 1 ]
   [[ "$output" == *"'web/nope'"* ]]
}

@test "missing database fails with an actionable message" {
   export KPSECRET_DB="$FIX/absent.kdbx"
   run kps get web/token
   [ "$status" -eq 1 ]
   [[ "$output" == *"database not found: $FIX/absent.kdbx"* ]]
}

@test "invalid password fd is rejected" {
   export KPSECRET_PASSWORD_FD=12
   run kps get web/token
   [ "$status" -eq 1 ]
   [[ "$output" == *"KPSECRET_PASSWORD_FD"* ]]
}

@test "no terminal and no password fd fails instead of hanging" {
   command -v setsid >/dev/null || skip "setsid not available"
   unset KPSECRET_PASSWORD_FD
   run timeout "$HANG_TIMEOUT_S" setsid -w "$KPSECRET" get web/token </dev/null
   [ "$status" -eq 1 ]
   [[ "$output" == *"no terminal"* ]]
}

@test "ls lists entries recursively" {
   run kps ls
   [ "$status" -eq 0 ]
   [[ "$output" == *"ssh/enc"* ]]
   [[ "$output" == *"web/token"* ]]
}

@test "unknown command and missing args are usage errors" {
   run kps frobnicate
   [ "$status" -eq 64 ]
   run kps ssh-add ssh/enc
   [ "$status" -eq 64 ]
}

@test "ssh-add loads a passphrase-protected key with one master prompt" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET" ssh-add ssh/enc id_ed25519 60 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   run ssh-add -l
   [[ "$output" == *"$(fingerprint_of "$FIX/enc_key")"* ]]
   assert_no_temp_leftovers
}

@test "ssh-add loads an unencrypted key without hanging" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET" ssh-add ssh/plain id_ed25519 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   run ssh-add -l
   [[ "$output" == *"$(fingerprint_of "$FIX/plain_key")"* ]]
   assert_no_temp_leftovers
}

@test "ssh-add sets the requested lifetime" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET" ssh-add ssh/plain id_ed25519 1 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   sleep 2
   run ssh-add -l
   [[ "$output" == *"no identities"* ]]
}

@test "ssh-add with a wrong key passphrase fails without hanging" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET" ssh-add ssh/badpass id_ed25519 5<"$MASTER_PW_FILE"
   [ "$status" -eq 1 ]
   [[ "$output" == *"wrong passphrase?"* ]]
   run ssh-add -l
   [[ "$output" == *"no identities"* ]]
   assert_no_temp_leftovers
}

@test "ssh-add with a missing attachment fails and names it" {
   run kps ssh-add ssh/enc id_rsa
   [ "$status" -eq 1 ]
   [[ "$output" == *"'id_rsa'"* ]]
   assert_no_temp_leftovers
}

@test "ssh-add rejects a non-numeric ttl" {
   run kps ssh-add ssh/enc id_ed25519 5m
   [ "$status" -eq 64 ]
}

@test "ssh-add without an agent explains how to start one" {
   unset SSH_AUTH_SOCK
   run kps ssh-add ssh/enc id_ed25519
   [ "$status" -eq 1 ]
   [[ "$output" == *"ssh-agent"* ]]
}

@test "secrets never appear in child process argv or environment" {
   local shim_dir="$BATS_TEST_TMPDIR/shims" log="$BATS_TEST_TMPDIR/exec.log"
   mkdir -p "$shim_dir"
   for tool in keepassxc-cli ssh-add head; do
      printf '#!/bin/sh\n{ echo "ARGV: $*"; env; } >>"%s"\nexec "%s" "$@"\n' \
         "$log" "$(command -v "$tool")" >"$shim_dir/$tool"
      chmod +x "$shim_dir/$tool"
   done
   PATH="$shim_dir:$PATH" run timeout "$HANG_TIMEOUT_S" \
      "$KPSECRET" ssh-add ssh/enc id_ed25519 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   grep -q 'ARGV: .*attachment-export' "$log"
   grep -q 'ARGV: -n 1' "$log"
   refute_in_file "$MASTER_PW" "$log"
   refute_in_file "$KEY_PASSPHRASE" "$log"
   refute_in_file 'PRIVATE KEY' "$log"
}

@test "ssh-add-for-host exits 3 without touching the agent when no rule matches" {
   run kps ssh-add-for-host nomatch.example nomatch.example
   [ "$status" -eq 3 ]
   run ssh-add -l
   [[ "$output" == *"no identities"* ]]
   assert_no_temp_leftovers
}

@test "ssh-add-for-host loads the mapped key" {
   run timeout "$HANG_TIMEOUT_S" "$KPSECRET" ssh-add-for-host 10.9.8.1 '' 60 5<"$MASTER_PW_FILE"
   [ "$status" -eq 0 ]
   run ssh-add -l
   [[ "$output" == *"$(fingerprint_of "$FIX/enc_key")"* ]]
}

@test "argument errors are reported before the password prompt" {
   unset KPSECRET_PASSWORD_FD
   run "$KPSECRET" ssh-add-for-host only-one-arg </dev/null
   [ "$status" -eq 64 ]
   [[ "$output" != *"no terminal"* ]]
   run "$KPSECRET" ssh-add ssh/enc id_ed25519 5m </dev/null
   [ "$status" -eq 64 ]
   [[ "$output" != *"no terminal"* ]]
}

@test "the default database is \$XDG_DATA_HOME/kpsecret/kpsecret.kdbx" {
   unset KPSECRET_DB
   export XDG_DATA_HOME="$BATS_TEST_TMPDIR/data"
   mkdir -p "$XDG_DATA_HOME/kpsecret"
   cp "$MAIN_DB" "$XDG_DATA_HOME/kpsecret/kpsecret.kdbx"
   run kps get web/token
   [ "$status" -eq 0 ]
   [ "$output" = "$TOKEN" ]
   rm "$XDG_DATA_HOME/kpsecret/kpsecret.kdbx"
   run kps get web/token
   [ "$status" -eq 1 ]
   [[ "$output" == *"database not found: $XDG_DATA_HOME/kpsecret/kpsecret.kdbx"* ]]
}
