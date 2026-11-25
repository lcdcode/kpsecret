# Shared fixtures: throwaway KeePassXC databases, SSH keys, and a per-test ssh-agent.

readonly MASTER_PW='correct horse battery'
readonly KEYED_PW='keyed master'
readonly KEY_PASSPHRASE='ssh key passphrase'
readonly TOKEN='t0ken with spaces'
readonly DECRYPT_MS=100
readonly HANG_TIMEOUT_S=30
readonly PW_FD=5
readonly VAULT_HOST_MAP='# pattern      entry       attachment

github.test    ssh/enc     id_ed25519
  gitlab.test  ssh/plain   id_ed25519
special.lab.test  ssh/enc  id_ed25519
*.LAB.test     ssh/plain   id_ed25519
10.9.8.*       ssh/enc     id_ed25519
myalias        ssh/plain   id_ed25519'

setup_file() {
   export FIX="$BATS_FILE_TMPDIR"
   export KPSECRET="$BATS_TEST_DIRNAME/../bin/kpsecret"
   export MAIN_DB="$FIX/main.kdbx"
   export KEYED_DB="$FIX/keyed.kdbx"
   export KEY_FILE="$FIX/keyed.key"
   export MASTER_PW_FILE="$FIX/master.pw"
   export KEYED_PW_FILE="$FIX/keyed.pw"
   export WRONG_PW_FILE="$FIX/wrong.pw"

   printf '%s\n' "$MASTER_PW" >"$MASTER_PW_FILE"
   printf '%s\n' "$KEYED_PW" >"$KEYED_PW_FILE"
   printf 'not the password\n' >"$WRONG_PW_FILE"

   ssh-keygen -q -t ed25519 -N "$KEY_PASSPHRASE" -C enc-key -f "$FIX/enc_key"
   ssh-keygen -q -t ed25519 -N '' -C plain-key -f "$FIX/plain_key"

   printf '%s\n%s\n' "$MASTER_PW" "$MASTER_PW" \
      | keepassxc-cli db-create -q -p -t "$DECRYPT_MS" "$MAIN_DB"
   main_kp mkdir web
   main_kp mkdir ssh
   main_add_entry web/token "$TOKEN" -u alice
   main_add_entry ssh/enc "$KEY_PASSPHRASE"
   main_add_entry ssh/badpass 'wrong passphrase'
   main_kp add ssh/plain
   main_kp attachment-import ssh/enc id_ed25519 "$FIX/enc_key"
   main_kp attachment-import ssh/badpass id_ed25519 "$FIX/enc_key"
   main_kp attachment-import ssh/plain id_ed25519 "$FIX/plain_key"
   main_add_entry -dash 'dash value'
   printf '%s\n' "$MASTER_PW" \
      | keepassxc-cli add -q --notes "$VAULT_HOST_MAP" -- "$MAIN_DB" ssh/hosts

   printf '%s\n%s\n' "$KEYED_PW" "$KEYED_PW" \
      | keepassxc-cli db-create -q -p --set-key-file "$KEY_FILE" -t "$DECRYPT_MS" "$KEYED_DB"
   printf '%s\n%s\n' "$KEYED_PW" 'keyed secret' \
      | keepassxc-cli add -q -k "$KEY_FILE" -p -- "$KEYED_DB" api
}

main_kp() {
   local subcommand=$1
   shift
   printf '%s\n' "$MASTER_PW" | keepassxc-cli "$subcommand" -q -- "$MAIN_DB" "$@"
}

main_add_entry() {
   # main_add_entry <entry> <password> [add options...]
   local entry=$1 password=$2
   shift 2
   printf '%s\n%s\n' "$MASTER_PW" "$password" \
      | keepassxc-cli add -q -p "$@" -- "$MAIN_DB" "$entry"
}

setup_test_env() {
   export KPSECRET_DB="$MAIN_DB"
   export KPSECRET_PASSWORD_FD=$PW_FD
   unset KPSECRET_KEYFILE
   export TMPDIR="$BATS_TEST_TMPDIR/tmp"
   mkdir -p "$TMPDIR"
   eval "$(ssh-agent -s -a "$BATS_TEST_TMPDIR/agent.sock")" >/dev/null
}

teardown() {
   ssh-agent -k >/dev/null 2>&1 || true
}

kps() {
   "$KPSECRET" "$@" 5<"$MASTER_PW_FILE"
}

fingerprint_of() {
   ssh-keygen -lf "$1.pub" | cut -d' ' -f2
}

refute_in_file() {
   # A bare `! grep` never fails a bats test: bash's errexit ignores negated commands.
   if grep -qF -- "$1" "$2"; then
      printf 'found forbidden text in %s: %s\n' "$2" "$1" >&2
      return 1
   fi
}

assert_no_temp_leftovers() {
   [ -z "$(ls -A "$TMPDIR")" ]
}
