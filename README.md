# kpsecret

Use secrets and SSH keys from a KeePassXC (KDBX) database on the command line: in scripts,
for `ssh`, `scp`, `sftp`, `rsync` and `mosh`, and for git over SSH. You type the master
password on every use. There is no unlock cache or daemon, and private keys never touch
disk unencrypted.

kpsecret is plain POSIX `sh` and runs on Linux and on Android under Termux. `install.sh`
detects the platform and uses its package manager.

Git integration: `git@github.com` and `git@gitlab.com` are supported (if you have ssh keys installed
in those platforms) - other hosts or your own servers can be added per the instructions below.

| Program                 | Purpose                                                          |
|-------------------------|------------------------------------------------------------------|
| `kpsecret`              | read an attribute, load an SSH key into an agent, list entries   |
| `kpsecret-ssh`          | ssh wrapper: throwaway agent, key from the vault, then real ssh  |
| `kpsecret-ssh-by-host`  | `kpsecret-ssh --by-host` for tools that take a bare program (`scp -S`) |
| `kpsecret-askpass`      | internal one-shot helper that hands the key passphrase to ssh-add |
| `install.sh`            | links the programs, adds shell aliases, configures git           |

Contents:
1. [Quick start](#1-quick-start)
2. [Installing](#2-installing)
3. [The database: create, back up, restore](#3-the-database-create-back-up-restore)
4. [Daily use](#4-daily-use)
5. [The vault layout and host map](#5-the-vault-layout-and-host-map)
6. [Adding a server](#6-adding-a-server)
7. [git over SSH](#7-git-over-ssh)
8. [Limits](#8-limits)
9. [Handling secrets in your scripts](#9-handling-secrets-in-your-scripts)
10. [Troubleshooting](#10-troubleshooting)
11. [Reference](#11-reference)
12. [Tests](#12-tests)
13. [License](#13-license)

## 1. Quick start

```sh
git clone https://github.com/lcdcode/kpsecret && cd kpsecret
./install.sh --deps            # installs missing packages, links programs, configures shell + git
```

On Termux, enable the x11 package repository first (see [Requirements](#requirements)).

Then open a new shell, put a database in place (section 3), and verify:

```sh
kpsecret ls                                  # prompts once, lists entries
kpsecret-ssh --by-host -T git@github.com     # "Hi <user>! ..." (GitHub exits 1 here; normal)
```

## 2. Installing

### Requirements

- POSIX `sh`, plus the usual coreutils, `grep`, `sed` and `awk`
- KeePassXC's `keepassxc-cli`, 2.7 or later
- the OpenSSH client (`ssh`, `ssh-agent`, `ssh-add`, `ssh-keygen`), 8.4 or later
- git 2.36 or later, for the git integration
- optional: `mosh`, `rsync`

**Termux:** the `keepassxc` package is in Termux's x11 repository, which isn't enabled on a
fresh install. Without it, `pkg install keepassxc` (and `install.sh --deps`) fails with
`Unable to locate package keepassxc`. Enable it once, then refresh the package lists:

```sh
pkg install x11-repo
pkg update
```

The x11 repository holds graphical programs and libraries. kpsecret uses only the command-line
`keepassxc-cli`, but the package also pulls in Qt and some X11 libraries.

### install.sh

`./install.sh` is safe to re-run. It changes only what's missing and reports every change.

| Step | What it does |
|------|--------------|
| dependencies | checks for the required commands. With `--deps`, installs them using `pkg` (Termux), `apt-get`, `dnf` or `pacman`, with `sudo` unless you're root. |
| programs | symlinks `kpsecret`, `kpsecret-ssh` and `kpsecret-ssh-by-host` into `~/.local/bin` |
| database dir | creates `${XDG_DATA_HOME:-~/.local/share}/kpsecret` (mode 700) |
| shell | writes `~/.config/kpsecret/shell.sh` (PATH and aliases) and sources it from an existing `~/.bashrc`/`~/.zshrc` in a marked block. If fish is installed, writes `~/.config/fish/conf.d/kpsecret.fish`. |
| git | writes `~/.config/git/kpsecret.inc` and adds `includeIf` entries for GitHub and GitLab SSH remotes (section 7) |

| Option | Effect |
|--------|--------|
| `--deps` | install missing dependencies |
| `--platform NAME` | override detection: `termux`, `apt`, `dnf`, `pacman` |
| `--bin-dir DIR` | link the programs somewhere other than `~/.local/bin` |
| `--git-host HOST` | configure git for HOST instead of the defaults (repeatable) |
| `--no-git`, `--no-aliases` | leave git or the shell configuration alone |
| `--hash-known-hosts` | add `HashKnownHosts yes` to `~/.ssh/config` |
| `--dry-run` | show what would change, without changing anything |
| `--uninstall` | remove everything install.sh added (never the database) |

It never overwrites a file it didn't create. Generated files carry a marker comment. If a
file of yours already exists at the same path, install.sh prints what it would have written
so you can merge it by hand. Exit status: `0` done, `1` a problem was reported, `2`
dependencies are missing.

The aliases are `kssh`, `kscp`, `ksftp`, `krsync` and `kmosh`. Each is the plain tool routed
through `kpsecret-ssh --by-host`.

### Manual setup

If you'd rather not run the script, these steps are equivalent:

```sh
ln -s "$PWD/bin/kpsecret" "$PWD/bin/kpsecret-ssh" "$PWD/bin/kpsecret-ssh-by-host" ~/.local/bin/
mkdir -p ~/.local/share/kpsecret && chmod 700 ~/.local/share/kpsecret

mkdir -p ~/.config/git
printf '[core]\n   sshCommand = kpsecret-ssh --by-host\n[ssh]\n   variant = ssh\n' \
   > ~/.config/git/kpsecret.inc
git config --global --add 'includeIf.hasconfig:remote.*.url:git@github.com:*/**.path' \
   ~/.config/git/kpsecret.inc                  # repeat for gitlab.com and other hosts
```

Then add the aliases to your shell's startup file. For bash/zsh:

```sh
alias kssh='kpsecret-ssh --by-host'
alias kscp='scp -S kpsecret-ssh-by-host'
alias ksftp='sftp -S kpsecret-ssh-by-host'
alias krsync="rsync -e 'kpsecret-ssh --by-host'"
alias kmosh="mosh --ssh='kpsecret-ssh --by-host'"
```

In fish, put the same lines in `~/.config/fish/conf.d/kpsecret.fish`, writing them as
`alias kssh 'kpsecret-ssh --by-host'` (no `=`). An `alias` typed at the fish prompt lasts only
for that session.

## 3. The database: create, back up, restore

The default location is `${XDG_DATA_HOME:-~/.local/share}/kpsecret/kpsecret.kdbx`. Set
`KPSECRET_DB` to use another path.

**Create** (only if you have no backup to restore):

```sh
DB=~/.local/share/kpsecret/kpsecret.kdbx
keepassxc-cli db-create -p "$DB"                 # optionally: --set-key-file <path>
keepassxc-cli mkdir "$DB" ssh
keepassxc-cli add --notes '# pattern  entry  attachment' "$DB" ssh/hosts
```

`db-create` calls the master password "optional". Set one anyway: kpsecret refuses an empty
master password. Use a dedicated database containing only what your command line needs, not
your main password vault.

**Your first SSH key, step by step.** This example sets up a key for GitHub. Every
`keepassxc-cli` command first asks for the master password (`Enter password to unlock ...`).

```sh
DB=~/.local/share/kpsecret/kpsecret.kdbx

# 1. Create a key pair in a private temp dir. Choose a passphrase when ssh-keygen asks.
d=$(mktemp -d)
ssh-keygen -t ed25519 -C github -f "$d/id_ed25519"
KEY=$d/id_ed25519                # to store a key you already have: KEY=~/.ssh/id_ed25519

# 2. Create an entry for it. At "Enter password for new entry:" type the key's passphrase
#    (press Enter if the key has none). kpsecret hands it to ssh-add for you later.
keepassxc-cli add -p "$DB" ssh/github

# 3. Attach the private key, and the public key so you can find it again later.
keepassxc-cli attachment-import "$DB" ssh/github id_ed25519 "$KEY"
keepassxc-cli attachment-import "$DB" ssh/github id_ed25519.pub "$KEY.pub"

# 4. Tell kpsecret which host uses this key. This replaces the whole host map; once you
#    have several rules, edit it as described in section 5.
keepassxc-cli edit --notes 'github.com  ssh/github  id_ed25519' "$DB" ssh/hosts

# 5. Check: the entry should list both attachments.
keepassxc-cli show --show-attachments "$DB" ssh/github

# 6. Give the public key to the service. On GitHub: Settings > SSH and GPG keys > New SSH key.
cat "$KEY.pub"

# 7. Test it. Expect one prompt, then "Hi <user>! ..."
kpsecret-ssh --by-host -T git@github.com

# 8. The key now lives in the database. Remove the temp copy:
rm -rf "$d"
```

If you stored an existing key from `~/.ssh` in step 1, delete it from there yourself once
step 7 works, and keep a backup of it until then. Repeat steps 1-7 for each further service
or server (section 6 has the short version), then **back up the database** (below).

**Back up.** You can rebuild everything else from this repo, **except for these three
things**:

1. **The database file.** Copy it somewhere off the machine after every change (a new key,
   a map edit). It's encrypted, so wherever you keep backups is fine. Attaching it to an
   entry in your main password vault works well. If the machine is a phone, remember that
   uninstalling an app deletes its private data, so keep the backup outside that app.
2. **The master password**, memorized or stored in your main vault.
3. **The key file**, if you use one (`KPSECRET_KEYFILE`). Keep it **separate** from the
   database backup. Otherwise a single stolen backup contains both factors.

The host map and every SSH key live inside the database, so they come back with it.

**Restore:**

```sh
mkdir -p ~/.local/share/kpsecret
cp /path/to/backup/kpsecret.kdbx ~/.local/share/kpsecret/
chmod 600 ~/.local/share/kpsecret/kpsecret.kdbx
kpsecret ls
```

Any KDBX-compatible app (KeePassXC, KeePassDX and others) can open and edit the database.
Don't have it open in a second program while `keepassxc-cli` writes to it, because one of the
two edits can be lost.

## 4. Daily use

```sh
kssh user@host                       # interactive login with the vault key
kssh user@host 'uptime'              # remote command
kscp file.txt user@host:/tmp/        # also ksftp, krsync, kmosh
git push                             # GitHub/GitLab SSH remotes go through the wrapper

token=$(kpsecret get web/github-token)            # Password attribute
user=$(kpsecret get web/github-token UserName)    # any attribute
kpsecret ssh-add ssh/github id_ed25519 300        # into your own agent for 5 minutes
```

Plain `ssh` is unchanged and never prompts. Use the `k*` aliases when you want a key from the
vault.

## 5. The vault layout and host map

| Entry          | Field         | Holds                                        |
|----------------|---------------|----------------------------------------------|
| `ssh/<name>`   | Password      | the key's passphrase (empty if none)         |
| `ssh/<name>`   | attachment    | `id_ed25519` (private key), optionally `id_ed25519.pub` |
| `ssh/hosts`    | Notes         | the host map                                 |
| any other      | any attribute | secrets for `kpsecret get`                   |

The host map lives inside the vault, so no file on disk records which key opens which
server. It has one rule per line. `#` starts a comment and blank lines are ignored:

```
# pattern            entry        attachment
github.com           ssh/github   id_ed25519
gitlab.com           ssh/gitlab   id_ed25519
*.lab.example.com    ssh/server   id_ed25519
10.0.0.*             ssh/server   id_ed25519
myserver             ssh/server   id_ed25519
```

- Patterns are shell globs (`*`, `?`, `[...]`) and matching ignores case. Each pattern is
  checked against two names: the **resolved HostName**, and the **host as you typed it** (an
  alias or an IP, without `user@`). `ssh -G <dest> | grep -E '^host(name)? '` shows both.
- **The first matching line wins.** Put specific patterns above broad ones. A final `*` line
  makes that key the default for every host.
- Globs treat IPs as text: `10.0.0.1*` also matches `10.0.0.100`.
- Entry and attachment names can't contain spaces. A malformed line fails loudly at connect
  time as `ssh/hosts:<line>`.

Because only the vault knows which hosts have keys, **every `kpsecret-ssh --by-host` call
prompts**, even for a host with no rule. In that case it says so and falls back to plain ssh
with your normal agent.

Edit the map in any KDBX app (it's the Notes field), or replace it from a file. The file must
contain the full map; delete it afterwards:

```sh
keepassxc-cli edit --notes "$(cat hosts.tmp)" "$DB" ssh/hosts                       # sh/bash
keepassxc-cli edit --notes (cat hosts.tmp | string collect) $DB ssh/hosts           # fish
```

## 6. Adding a server

```sh
DB=~/.local/share/kpsecret/kpsecret.kdbx
NAME=newsrv                          # entry becomes ssh/newsrv
TARGET=admin@203.0.113.20

d=$(mktemp -d)
ssh-keygen -t ed25519 -C "$NAME" -f "$d/id_ed25519"                   # choose a passphrase
keepassxc-cli add -p "$DB" "ssh/$NAME"                                # Password = passphrase
keepassxc-cli attachment-import "$DB" "ssh/$NAME" id_ed25519 "$d/id_ed25519"
keepassxc-cli attachment-import "$DB" "ssh/$NAME" id_ed25519.pub "$d/id_ed25519.pub"

ssh-copy-id -i "$d/id_ed25519.pub" "$TARGET"          # through a login that works today, or:
kpsecret-ssh --by-host "$TARGET" \
   'umask 077; mkdir -p .ssh; cat >> .ssh/authorized_keys' < "$d/id_ed25519.pub"
rm -rf "$d"
```

Then add a map rule (`203.0.113.20  ssh/newsrv  id_ed25519`), above any broader pattern.
Check it with `kpsecret-ssh --by-host "$TARGET" true`, which should prompt once and exit 0.
Finally, **back up the database** (section 3).

- To reuse an existing key on another server, skip the key generation. Install the
  existing `.pub` on the new server and add a map rule pointing at the existing entry.
- For GitHub and GitLab, paste the `.pub` into the account's SSH key settings.
- **Verify host keys on first connect.** The first connection to a new server trusts whatever
  host key it presents. Compare the fingerprint ssh shows against one you get another way, for
  example from `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server's console.

**Loading a key without kpsecret** (for example while bootstrapping a new machine): export it
to a private temp dir and add it from the file:

```sh
d=$(mktemp -d)
keepassxc-cli attachment-export "$DB" ssh/github id_ed25519 "$d/k" && chmod 600 "$d/k" \
   && ssh-add -t 300 "$d/k"
rm -rf "$d"
```

The exported file is still encrypted with the key's passphrase. Avoid
`keepassxc-cli ... --stdout | ssh-add -`: when `ssh-add` reads a key from stdin, it prompts for
the passphrase **with echo on**.

## 7. git over SSH

`core.sshCommand` applies to the whole repo, not to individual remotes, so a repo with both a
GitHub and a GitLab remote relies on the host map to pick the right key. The `includeIf`
entries apply the wrapper only to repos with a matching SSH remote, in both the
`git@host:path` and `ssh://git@host/path` forms. They also apply during `git clone`. SSH
remotes on other hosts keep using plain ssh and never prompt. HTTPS remotes don't use ssh at
all. To add a host later, run `./install.sh --git-host <host>`, or repeat the
`git config --global --add 'includeIf...'` line from 2.

`ssh.variant = ssh` matters. Without it, git doesn't recognize the command name and first runs
it with `-G` to check whether it's OpenSSH. The wrapper passes that probe straight to ssh
without prompting, but setting the variant skips the extra process.

A remote with two URLs (GitHub and GitLab under one `origin`) makes two connections per push,
so it prompts twice, once per key. That's by design.

## 8. Limits

- **mosh:** ssh is used only to start `mosh-server`, and the throwaway agent exits within
  seconds. After that the session runs on mosh's own key, so reconnects never prompt. A
  long-lived session stays open whether or not you're at the keyboard.
- **ProxyJump:** only the destination's key is loaded, so a jump host that needs a different key
  fails to authenticate.
- **ControlMaster/ControlPersist:** a persisted master connection lets later sessions skip
  authentication entirely, which undoes prompt-every-time. Leave it off for vault hosts.
- **Agent forwarding (`-A`):** this forwards only the throwaway agent, and its key expires
  after 60 seconds.
- **No terminal** (for example a background job): the prompt fails fast instead of hanging. For
  unattended use, `KPSECRET_PASSWORD_FD` reads the master password from a file descriptor,
  which means you have to store that password somewhere.
- **What's still visible on disk:** shell history, `~/.ssh/config` `Host` blocks and git remotes
  all show hostnames. `HashKnownHosts` (`./install.sh --hash-known-hosts`, then
  `ssh-keygen -H` and delete `~/.ssh/known_hosts.old`) hides names in `known_hosts` only from a
  casual reader, since IPs and guessable names can be brute-forced.

## 9. Handling secrets in your scripts

- Command-line arguments and environment variables are readable by every process running as
  your uid (`/proc/<pid>/cmdline`, `/proc/<pid>/environ`), and that includes AI coding agents.
  Pass secrets through stdin or pipes, for example
  `kpsecret get registry/ghcr | docker login ghcr.io -u me --password-stdin`, or
  `curl --config -` with a `header = "Authorization: Bearer ..."` line on stdin.
- Avoid `export TOKEN=$(kpsecret get ...)`, because every child process inherits it.
- kpsecret limits exposure but can't stop a same-uid attacker. Such a process could read shell
  memory or race the FIFO while a call is running.
- The master password prompt reads from `/dev/tty`, so it works even when stdin is a pipe.

## 10. Troubleshooting

| Symptom | Cause and fix |
|---------|---------------|
| `Permission denied (publickey)` with **no** password prompt | The wrapper wasn't used. `git config --show-origin core.sshCommand` should name `kpsecret.inc`; if not, run `./install.sh` or add the host with `--git-host`. For plain ssh, use `kssh`. |
| Two prompts on one `git push` | Either the remote has two URLs (by design, see 7), or `ssh.variant` is missing: `git config --show-origin ssh.variant`. |
| `cannot read the host map (Notes of entry 'ssh/hosts')` | The entry is missing or renamed. Create it (section 3) or set `KPSECRET_SSH_MAP_ENTRY`. |
| `ssh/hosts:<n>: expected 'pattern entry attachment'` | Line `n` of the map doesn't have exactly three fields. |
| `no vault key matches this host; using plain ssh` | No rule matches. Compare `ssh -G <dest> \| grep -E '^host(name)? '` with the map. |
| `no terminal for the password prompt` | It ran without a tty (cron, a background job). Run it from a terminal, or see `KPSECRET_PASSWORD_FD`. |
| `ssh-add failed ... (wrong passphrase?)` | The entry's Password doesn't match the key's passphrase. Fix it with `keepassxc-cli edit -p "$DB" ssh/<name>`. |
| `Unable to locate package keepassxc` (Termux) | Enable the x11 repository: `pkg install x11-repo && pkg update` (see [Requirements](#requirements)). |
| `database not found` | Put the database at the default path (section 3) or set `KPSECRET_DB`. |
| `path ... too long for Unix domain socket` | `$TMPDIR` is too long for the agent socket (a limit of about 108 bytes). Use a shorter `TMPDIR`. |
| `ssh-agent`: `Couldn't prepare agent socket` | OpenSSH 10 puts sockets under `~/.ssh/agent/`: `mkdir -p ~/.ssh/agent && chmod 700 ~/.ssh ~/.ssh/agent`. The wrappers aren't affected. |
| `kpsecret: command not found` | `~/.local/bin` isn't on `PATH` yet. Open a new shell after `install.sh`, or check `--bin-dir`. |
| fish: `No matches for wildcard` | A `*` wasn't quoted, for example in an `includeIf` key. Wrap it in single quotes. |
| GitHub `ssh -T` exits 1 | That's normal. GitHub offers no shell, so look for the "Hi" message instead. |

## 11. Reference

```
kpsecret get <entry> [attribute]                 print an attribute (default: Password)
kpsecret ssh-add <entry> <attachment> [ttl]      load a key into $SSH_AUTH_SOCK (default 300s)
kpsecret ssh-add-for-host <hostname> <typed> [ttl]
                                                 load the key the host map picks; exit 3 if none
kpsecret ls [group]                              list entries

kpsecret-ssh <entry> <attachment> <ssh args...>  ssh with a fixed vault key
kpsecret-ssh --by-host <ssh args...>             ssh with the key the host map picks
kpsecret-ssh-by-host <ssh args...>               same, for scp -S / sftp -S
```

| Variable                 | Purpose                                                         |
|--------------------------|-----------------------------------------------------------------|
| `KPSECRET_DB`            | database path (default `${XDG_DATA_HOME:-~/.local/share}/kpsecret/kpsecret.kdbx`) |
| `KPSECRET_KEYFILE`       | key file for the database                                       |
| `KPSECRET_PASSWORD_FD`   | read the master password from this fd (0-8) instead of `/dev/tty` |
| `KPSECRET_SSH_MAP_ENTRY` | vault entry whose Notes hold the host map (default `ssh/hosts`) |
| `KPSECRET_ASKPASS`       | override the path of the askpass helper                         |
| `KPSECRET_BIN`           | override the path of `kpsecret` used by `kpsecret-ssh`          |
| `KPSECRET_SSH_BIN`       | override the ssh binary `kpsecret-ssh` runs (used by tests)     |

Exit codes: `0` success; `1` failure (the message names the entry, database or host); `3` no
host-map rule matched (`ssh-add-for-host`); `64` usage error; `130`/`143` interrupted.
`kpsecret-ssh` otherwise exits with ssh's own status.

How a key is loaded: the master password is read once and fed to each `keepassxc-cli` call
on stdin. The private key goes to `ssh-add -` through a pipe. The passphrase is staged in a
FIFO inside a mode-0700 temp dir and handed over by `kpsecret-askpass` exactly once, so a wrong
passphrase fails instead of hanging. `kpsecret-ssh` runs its agent with fds 3-9 closed, so an
orphaned agent can't hold the caller's pipes open, and kills it when ssh exits.

## 12. Tests

```sh
npm install     # bats-core 1.13.0
npm test        # shellcheck + bats (needs shellcheck, keepassxc-cli and OpenSSH installed)
```

The integration tests use real `keepassxc-cli`, `ssh-keygen` and `ssh-agent` against throwaway
databases, with a fake `ssh` that records what it receives. `install.sh` is tested against a
sandbox `HOME`, with fake package managers. One test wraps `keepassxc-cli`, `ssh-add` and
`head` in shims that log their argv and environment, and fails if the master password, the
key passphrase, or private key material shows up in either. Each test unlocks real
databases, so a full run takes a while on slow hardware.

## 13. License

Copyright (C) 2026 lcdcode

kpsecret is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. 

See [LICENSE](LICENSE) for details.
