#!/usr/bin/env bats
# Tests for install.sh against a sandbox HOME. Nothing here touches the real user config.

bats_require_minimum_version 1.5.0

setup() {
   export INSTALL="$BATS_TEST_DIRNAME/../install.sh"
   REPO_BIN=$(cd "$BATS_TEST_DIRNAME/../bin" && pwd -P)
   export REPO_BIN
   export HOME="$BATS_TEST_TMPDIR/home"
   mkdir -p "$HOME"
   unset XDG_CONFIG_HOME XDG_DATA_HOME TERMUX_VERSION GIT_CONFIG_GLOBAL
   export GIT_CONFIG_NOSYSTEM=1
   printf '# user bashrc\nexport FOO=1\n' >"$HOME/.bashrc"
   mkdir -p "$HOME/.config/fish"
   if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo "; fi
   export SUDO
}

readonly INSTALL_SH_COMMANDS='sh env dirname id git mkdir chmod ln readlink grep cat sed awk mv
   rm sort ssh ssh-agent ssh-add ssh-keygen keepassxc-cli'

path_without() {
   # Prints a PATH dir with just the commands install.sh uses, minus the ones named. (Linking
   # a whole bin dir is far too slow on Android, where every fork costs ~0.2s.)
   local dir="$BATS_TEST_TMPDIR/path" cmd skip
   mkdir -p "$dir"
   for cmd in $INSTALL_SH_COMMANDS; do
      for skip in "$@"; do
         [ "$cmd" = "$skip" ] && continue 2
      done
      ln -s "$(command -v "$cmd")" "$dir/$cmd"
   done
   printf '%s' "$dir"
}

fake_command() {
   # fake_command <dir> <name> [extra shell]: logs its arguments, then runs the extra shell.
   printf '#!/bin/sh\necho "%s $*" >>"%s/fake.log"\n%s\n' "$2" "$BATS_TEST_TMPDIR" "${3:-}" \
      >"$1/$2"
   chmod +x "$1/$2"
}

snapshot_home() {
   (cd "$HOME" && find . -print0 | sort -z | xargs -0 ls -ld --time-style=+ 2>/dev/null \
      | awk '{ $6 = ""; print }'; find . -type f -exec cksum {} + | sort)
}

git_ssh_command_in() {
   # git_ssh_command_in <remote url>: core.sshCommand as seen by a repo with that remote.
   local repo="$BATS_TEST_TMPDIR/repo-$RANDOM"
   git init -q "$repo"
   git -C "$repo" remote add origin "$1"
   git -C "$repo" config core.sshCommand || true
}

@test "fresh install links programs, writes config, and configures git" {
   run "$INSTALL"
   [ "$status" -eq 0 ]
   for p in kpsecret kpsecret-ssh kpsecret-ssh-by-host; do
      [ "$(readlink "$HOME/.local/bin/$p")" = "$REPO_BIN/$p" ]
   done
   [ "$(stat -c %a "$HOME/.local/share/kpsecret")" = 700 ]
   grep -qF "alias kssh='kpsecret-ssh --by-host'" "$HOME/.config/kpsecret/shell.sh"
   grep -qF "alias kssh 'kpsecret-ssh --by-host'" "$HOME/.config/fish/conf.d/kpsecret.fish"
   grep -qF '# >>> kpsecret >>>' "$HOME/.bashrc"
   grep -qF 'export FOO=1' "$HOME/.bashrc"
   grep -qF 'sshCommand = kpsecret-ssh --by-host' "$HOME/.config/git/kpsecret.inc"
   [ "$(git config --global --get-regexp '^includeif\.' | wc -l)" -eq 4 ]
}

@test "linked programs find their helpers through the symlinks" {
   "$INSTALL" >/dev/null
   run "$HOME/.local/bin/kpsecret" --help
   [ "$status" -eq 64 ]
   [[ "$output" == *"usage: kpsecret get"* ]]
   run "$HOME/.local/bin/kpsecret-ssh-by-host"
   [ "$status" -eq 64 ]
}

@test "re-running changes nothing" {
   "$INSTALL" >/dev/null
   local before
   before=$(snapshot_home)
   run "$INSTALL"
   [ "$status" -eq 0 ]
   [[ "$output" != *"link "* && "$output" != *"write "* && "$output" != *"git: "* ]]
   [ "$(snapshot_home)" = "$before" ]
   [ "$(grep -c '# >>> kpsecret >>>' "$HOME/.bashrc")" -eq 1 ]
}

@test "git uses kpsecret-ssh only for the configured hosts" {
   "$INSTALL" >/dev/null
   [ "$(git_ssh_command_in git@github.com:me/r.git)" = "kpsecret-ssh --by-host" ]
   [ "$(git_ssh_command_in ssh://git@gitlab.com/me/r.git)" = "kpsecret-ssh --by-host" ]
   [ -z "$(git_ssh_command_in https://github.com/me/r.git)" ]
   [ -z "$(git_ssh_command_in git@codeberg.org:me/r.git)" ]
   [ "$(git config --global ssh.variant || true)" = "" ]
}

@test "--git-host replaces the default hosts" {
   "$INSTALL" --git-host codeberg.org >/dev/null
   [ "$(git_ssh_command_in git@codeberg.org:me/r.git)" = "kpsecret-ssh --by-host" ]
   [ -z "$(git_ssh_command_in git@github.com:me/r.git)" ]
}

@test "--dry-run reports but changes nothing" {
   local before
   before=$(snapshot_home)
   run "$INSTALL" --dry-run --hash-known-hosts
   [ "$status" -eq 0 ]
   [[ "$output" == *"would link"* && "$output" == *"would git: "* ]]
   [[ "$output" == *"would add 'HashKnownHosts yes'"* ]]
   [ "$(snapshot_home)" = "$before" ]
}

@test "existing user files are never overwritten" {
   mkdir -p "$HOME/.local/bin" "$HOME/.config/fish/conf.d"
   printf 'mine\n' >"$HOME/.local/bin/kpsecret"
   printf '# my own fish config\n' >"$HOME/.config/fish/conf.d/kpsecret.fish"
   run "$INSTALL"
   [ "$status" -eq 1 ]
   [ "$(cat "$HOME/.local/bin/kpsecret")" = mine ]
   [ "$(cat "$HOME/.config/fish/conf.d/kpsecret.fish")" = '# my own fish config' ]
   [[ "$output" == *"not replacing $HOME/.local/bin/kpsecret"* ]]
   [[ "$output" == *"merge by hand"* ]]
}

@test "--uninstall removes what install added and keeps everything else" {
   git config --global user.name tester
   "$INSTALL" --hash-known-hosts >/dev/null
   mkdir -p "$HOME/.local/share/kpsecret" && touch "$HOME/.local/share/kpsecret/kpsecret.kdbx"
   run "$INSTALL" --uninstall
   [ "$status" -eq 0 ]
   [ ! -e "$HOME/.local/bin/kpsecret" ] && [ ! -e "$HOME/.local/bin/kpsecret-ssh" ]
   [ ! -e "$HOME/.config/kpsecret/shell.sh" ]
   [ ! -e "$HOME/.config/fish/conf.d/kpsecret.fish" ]
   [ ! -e "$HOME/.config/git/kpsecret.inc" ]
   [ "$(cat "$HOME/.bashrc")" = "$(printf '# user bashrc\nexport FOO=1\n')" ]
   [ -z "$(git config --global --get-regexp '^includeif\.' || true)" ]
   [ "$(git config --global user.name)" = tester ]
   [ -f "$HOME/.local/share/kpsecret/kpsecret.kdbx" ]
   grep -q '^HashKnownHosts yes' "$HOME/.ssh/config"
   run "$INSTALL" --uninstall
   [ "$status" -eq 0 ]
   [[ "$output" != *"remove "* ]]
}

@test "--no-git and --no-aliases leave those areas alone" {
   run "$INSTALL" --no-git --no-aliases
   [ "$status" -eq 0 ]
   [ -L "$HOME/.local/bin/kpsecret" ]
   [ ! -e "$HOME/.gitconfig" ] && [ ! -e "$HOME/.config/git/kpsecret.inc" ]
   [ ! -e "$HOME/.config/kpsecret/shell.sh" ]
   ! grep -qF 'kpsecret' "$HOME/.bashrc" || false
}

@test "missing dependencies are reported with the platform's install command" {
   local fake_path
   fake_path=$(path_without keepassxc-cli)
   run env PATH="$fake_path" "$INSTALL" --platform apt --no-aliases
   [ "$status" -eq 2 ]
   [[ "$output" == *"missing: keepassxc-cli"* ]]
   [[ "$output" == *"${SUDO}apt-get install -y keepassxc openssh-client git"* ]]
   run env PATH="$fake_path" TERMUX_VERSION=0.119 "$INSTALL" --no-aliases
   [ "$status" -eq 2 ]
   [[ "$output" == *"platform: termux"* ]]
   [[ "$output" == *"Install with: pkg install -y keepassxc openssh git"* ]]
}

@test "--deps installs through pkg on Termux, without sudo" {
   local fake_path
   fake_path=$(path_without keepassxc-cli sudo pkg)
   fake_command "$fake_path" pkg "printf '#!/bin/sh\n' >'$fake_path/keepassxc-cli'; \
chmod +x '$fake_path/keepassxc-cli'"
   run env PATH="$fake_path" TERMUX_VERSION=0.119 "$INSTALL" --deps --no-aliases
   [ "$status" -eq 0 ]
   [ "$(cat "$BATS_TEST_TMPDIR/fake.log")" = "pkg install -y keepassxc openssh git" ]
}

@test "--deps uses sudo with apt when not root" {
   [ -n "$SUDO" ] || skip "running as root"
   local fake_path
   fake_path=$(path_without keepassxc-cli sudo apt-get)
   fake_command "$fake_path" sudo 'exec "$@"'
   fake_command "$fake_path" apt-get
   run env PATH="$fake_path" "$INSTALL" --platform apt --deps --no-aliases
   [ "$status" -eq 2 ]
   [[ "$output" == *"still missing after install: keepassxc-cli"* ]]
   grep -qx 'sudo apt-get install -y keepassxc openssh-client git' "$BATS_TEST_TMPDIR/fake.log"
   grep -qx 'apt-get install -y keepassxc openssh-client git' "$BATS_TEST_TMPDIR/fake.log"
}

@test "--hash-known-hosts adds the option once and keeps an existing ssh config" {
   mkdir -p "$HOME/.ssh"
   printf 'Host old\n   HostName 192.0.2.1\n' >"$HOME/.ssh/config"
   "$INSTALL" --hash-known-hosts >/dev/null
   "$INSTALL" --hash-known-hosts >/dev/null
   [ "$(grep -c '^HashKnownHosts yes' "$HOME/.ssh/config")" -eq 1 ]
   grep -qF 'HostName 192.0.2.1' "$HOME/.ssh/config"
   [ "$(stat -c %a "$HOME/.ssh/config")" = 600 ]
}

@test "the generated shell file sets PATH once and defines the aliases" {
   "$INSTALL" >/dev/null
   run sh -c '. "$HOME/.config/kpsecret/shell.sh"; . "$HOME/.config/kpsecret/shell.sh"
      printf "%s\n" "$PATH" | tr ":" "\n" | grep -c "^$HOME/.local/bin\$"; alias kssh'
   [ "$status" -eq 0 ]
   [ "${lines[0]}" = 1 ]
   [[ "${lines[1]}" == *"kpsecret-ssh --by-host"* ]]
}

@test "the generated fish file is valid fish" {
   command -v fish >/dev/null || skip "fish not installed"
   "$INSTALL" >/dev/null
   fish --no-execute "$HOME/.config/fish/conf.d/kpsecret.fish"
}

@test "bad arguments are usage errors" {
   run "$INSTALL" --frobnicate
   [ "$status" -eq 64 ]
   run "$INSTALL" --bin-dir relative/dir
   [ "$status" -eq 1 ]
   [[ "$output" == *"absolute path"* ]]
   run "$INSTALL" --platform beos
   [ "$status" -eq 1 ]
}
