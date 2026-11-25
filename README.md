# kpsecret

Use secrets and SSH keys from a KeePassXC database in Termux: in scripts, for `ssh`, `scp`,
`sftp`, `rsync`, `mosh`, and git over SSH. You type the master password on every use. There
is no unlock cache or daemon, and private keys never touch disk unencrypted.

| Program                 | Purpose                                                          |
|-------------------------|------------------------------------------------------------------|
| `kpsecret`              | read an attribute, load an SSH key into an agent, list entries   |
| `kpsecret-ssh`          | ssh wrapper: throwaway agent, key from the vault, then real ssh  |
| `kpsecret-ssh-by-host`  | `kpsecret-ssh --by-host` for tools that take a bare program (`scp -S`) |
| `kpsecret-askpass`      | internal one-shot helper that hands the key passphrase to ssh-add |

Contents:
1. [What to back up](#1-what-to-back-up)
2. [Setup from scratch](#2-setup-from-scratch)
3. [Creating a new database](#3-creating-a-new-database)
4. [Daily use](#4-daily-use)
5. [The vault layout and host map](#5-the-vault-layout-and-host-map)
6. [Adding a server](#6-adding-a-server)
7. [git over SSH](#7-git-over-ssh)
8. [Limits](#8-limits)
9. [Handling secrets in your scripts](#9-handling-secrets-in-your-scripts)
10. [Troubleshooting](#10-troubleshooting)
11. [Reference](#11-reference)
12. [Tests](#12-tests)

## 1. What to back up

You can rebuild everything in this README from the repo, **except for these three things**.
Without them nothing can be recovered:

1. **The database file**, `~/.local/share/kpsecret/termux.kdbx`. It sits in Termux's private
   home, so uninstalling Termux or clearing its data deletes it. After every change (a new
   key, a map edit), copy it somewhere outside Termux. The file is encrypted, so it's safe to
   keep wherever you already keep backups:
   ```sh
   termux-setup-storage                     # once; grants access to ~/storage/shared
   cp ~/.local/share/kpsecret/termux.kdbx ~/storage/shared/Documents/
   ```
   Alternatively, attach it to an entry in your main KeePass vault, which is already backed up.
2. **The master password**, memorized or stored in your main vault.
3. **The key file**, if you use one (`KPSECRET_KEYFILE`). Keep it **separate** from the
   database backup. Otherwise a single stolen backup contains both factors.

The host map and every SSH key live inside the database, so they come back with it.

## 2. Setup from scratch

This assumes an empty Termux and a backed-up `termux.kdbx` (see 1). Run the code blocks in
**bash** (type `bash` first if your shell is fish). Blocks marked *fish* are config file
contents.

### 2.1 Packages

```sh
pkg update
pkg install keepassxc openssh git mosh rsync     # runtime
pkg install nodejs shellcheck                    # only to run the tests
```

### 2.2 Restore the database

```sh
termux-setup-storage                             # if the backup is in shared storage
mkdir -p ~/.local/share/kpsecret
cp ~/storage/shared/Documents/termux.kdbx ~/.local/share/kpsecret/
chmod 600 ~/.local/share/kpsecret/termux.kdbx
keepassxc-cli ls -R -f ~/.local/share/kpsecret/termux.kdbx    # prompts; lists entries
```

If you restored a key file too, keep it inside Termux (for example `~/.local/share/kpsecret/`)
and put `export KPSECRET_KEYFILE=...` (bash) or `set -gx KPSECRET_KEYFILE ...` (fish) in your
shell config.

### 2.3 Get the code (bootstrap)

The repo is private, so cloning it needs the GitHub key, and `kpsecret` isn't installed yet.
Load the key by hand for this one clone:

```sh
DB=~/.local/share/kpsecret/termux.kdbx
eval "$(ssh-agent -s -a "$PREFIX/tmp/bootstrap-agent.sock")"
d=$(mktemp -d)
keepassxc-cli attachment-export "$DB" ssh/github id_ed25519 "$d/id_ed25519" \
   && chmod 600 "$d/id_ed25519" && ssh-add -t 300 "$d/id_ed25519"   # master pw, then key pw
rm -rf "$d"
mkdir -p ~/projects && git clone git@github.com:lcdcode/kpsecret.git ~/projects/kpsecret
ssh-agent -k
```

The exported file is the key **still encrypted with its passphrase**, and it's deleted as soon
as it's loaded. Don't shortcut this with `... --stdout | ssh-add -`: when `ssh-add` reads a key
from stdin, it prompts for the passphrase **with echo on**, so the passphrase shows on screen.

### 2.4 Install the programs

```sh
mkdir -p ~/.local/bin
ln -sf ~/projects/kpsecret/bin/kpsecret ~/projects/kpsecret/bin/kpsecret-ssh \
   ~/projects/kpsecret/bin/kpsecret-ssh-by-host ~/.local/bin/
```

The helpers find each other through the symlinks, so `kpsecret-askpass` doesn't need a link.
Termux doesn't put `~/.local/bin` on `PATH` by default. In fish, run this once (it's
persistent):

```fish
fish_add_path ~/.local/bin
```

### 2.5 Shell aliases

*fish*, in `~/.config/fish/conf.d/kpsecret.fish`. Fish loads every file in `conf.d` at startup.
An `alias` typed at the prompt lasts only for that session.

```fish
alias kssh 'kpsecret-ssh --by-host'
alias kscp 'scp -S kpsecret-ssh-by-host'
alias ksftp 'sftp -S kpsecret-ssh-by-host'
alias krsync "rsync -e 'kpsecret-ssh --by-host'"
alias kmosh "mosh --ssh='kpsecret-ssh --by-host'"
```

Open a new shell, or run `source ~/.config/fish/conf.d/kpsecret.fish`, then check with
`type kssh`.

### 2.6 git

```sh
git config --global user.name  "<name>"
git config --global user.email "<email or GitHub noreply address>"
git config --global init.defaultBranch main

mkdir -p ~/.config/git
printf '[core]\n   sshCommand = kpsecret-ssh --by-host\n[ssh]\n   variant = ssh\n' \
   > ~/.config/git/kpsecret.inc
git config --global --add 'includeIf.hasconfig:remote.*.url:git@github.com:*/**.path' \
   ~/.config/git/kpsecret.inc
git config --global --add 'includeIf.hasconfig:remote.*.url:git@gitlab.com:*/**.path' \
   ~/.config/git/kpsecret.inc
```

Keep the single quotes around the `includeIf...` keys, because fish would try to expand the
`*` as a glob. Running the `--add` lines twice adds duplicate entries. That's harmless, but
check with `git config --global --get-regexp includeif`. Section 7 explains the setup.

### 2.7 SSH client

```sh
mkdir -p ~/.ssh && chmod 700 ~/.ssh
if ! grep -q '^HashKnownHosts' ~/.ssh/config 2>/dev/null; then
   { printf 'HashKnownHosts yes\n\n'; cat ~/.ssh/config 2>/dev/null || true; } > ~/.ssh/config.new
   mv ~/.ssh/config.new ~/.ssh/config
fi
chmod 600 ~/.ssh/config
```

`known_hosts` starts out empty, so the **first connection to each host trusts whatever host
key it presents**. Compare the fingerprint ssh shows against one you get another way, for
example from `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server's console.
GitHub and GitLab publish theirs in their docs.

### 2.8 Verify

Each of these should prompt for the master password **once**:

```sh
kpsecret ls                                    # lists entries, including ssh/hosts
kpsecret-ssh --by-host -T git@github.com       # "Hi <user>! ..." (GitHub exits 1 here; normal)
kpsecret-ssh --by-host -T git@gitlab.com       # "Welcome to GitLab, @<user>!"
cd ~/projects/kpsecret && git fetch            # works through the includeIf
git config --show-origin core.sshCommand       # shows ~/.config/git/kpsecret.inc
```

## 3. Creating a new database

This is only needed if you have no backup to restore.

```sh
DB=~/.local/share/kpsecret/termux.kdbx
mkdir -p ~/.local/share/kpsecret
keepassxc-cli db-create -p "$DB"                 # optionally: --set-key-file <path>
keepassxc-cli mkdir "$DB" ssh
keepassxc-cli add --notes '# pattern  entry  attachment' "$DB" ssh/hosts
```

Then add a key for each service (section 6) and back up the file (section 1). KeePassDX
can open the database in place: in Android's file picker, Termux's home shows up as "Termux".
Don't have it open in KeePassDX while `keepassxc-cli` writes to it, because one of the two
edits can be lost.

## 4. Daily use

```sh
kssh user@host                       # interactive login with the vault key
kssh user@host 'uptime'              # remote command
kscp file.txt user@host:/tmp/        # also ksftp, krsync, kmosh
git push                             # GitHub/GitLab remotes go through the wrapper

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

The host map has one rule per line. `#` starts a comment and blank lines are ignored:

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

To replace the whole map from a file (the file must contain the full map; delete it afterwards):

```sh
keepassxc-cli edit --notes "$(cat ~/hosts.tmp)" "$DB" ssh/hosts                     # bash
keepassxc-cli edit --notes (cat ~/hosts.tmp | string collect) $DB ssh/hosts         # fish
```

Keep that file in `~/`, not in `~/storage/shared`, because other apps can read shared storage.
For small changes, editing the Notes field in KeePassDX is easiest.

## 6. Adding a server

```sh
DB=~/.local/share/kpsecret/termux.kdbx
NAME=newsrv                          # entry becomes ssh/newsrv
TARGET=admin@203.0.113.20

d=$(mktemp -d)
ssh-keygen -t ed25519 -C "$NAME-termux" -f "$d/id_ed25519"           # choose a passphrase
keepassxc-cli add -p "$DB" "ssh/$NAME"                                # Password = passphrase
keepassxc-cli attachment-import "$DB" "ssh/$NAME" id_ed25519 "$d/id_ed25519"
keepassxc-cli attachment-import "$DB" "ssh/$NAME" id_ed25519.pub "$d/id_ed25519.pub"

ssh-copy-id -i "$d/id_ed25519.pub" "$TARGET"          # through a login that works today, or:
kpsecret-ssh --by-host "$TARGET" \
   'umask 077; mkdir -p .ssh; cat >> .ssh/authorized_keys' < "$d/id_ed25519.pub"
rm -rf "$d"
```

Then add a map rule (`203.0.113.20  ssh/newsrv  id_ed25519`) in KeePassDX, above any broader
pattern. Check it with `kpsecret-ssh --by-host "$TARGET" true`, which should prompt once and
exit 0. Finally, **back up the database** (section 1).

To reuse an existing key on another server, skip the key generation. Install the existing
`.pub` on the new server and add a map rule pointing at the existing entry.

For GitHub and GitLab, paste the `.pub` into the account's SSH key settings instead of using
`ssh-copy-id`.

## 7. git over SSH

`core.sshCommand` applies to the whole repo, not to individual remotes, so a repo with both a
GitHub and a GitLab remote relies on the host map to pick the right key. The `includeIf`
blocks from 2.6 apply the wrapper only to repos with a GitHub or GitLab SSH remote. They also
apply during `git clone`. SSH remotes on other hosts keep using plain ssh and never prompt.
HTTPS remotes don't use ssh at all.

`ssh.variant = ssh` matters. Without it, git doesn't recognize the command name and first runs
it with `-G` to check whether it's OpenSSH. The wrapper passes that probe straight to ssh
without prompting, but setting the variant skips the extra process.

A remote with two URLs (GitHub and GitLab under one `origin`) makes two connections per push,
so it prompts twice, once per key. That's by design.

## 8. Limits

- **mosh:** ssh is used only to start `mosh-server`, and the throwaway agent exits within
  seconds. After that the session runs on mosh's own key, so reconnects never prompt. A
  long-lived session stays open whether or not you're at the phone.
- **ProxyJump:** only the destination's key is loaded, so a jump host that needs a different key
  fails to authenticate.
- **ControlMaster/ControlPersist:** a persisted master connection lets later sessions skip
  authentication entirely, which undoes prompt-every-time. Leave it off for vault hosts.
- **Agent forwarding (`-A`):** this forwards only the throwaway agent, and its key expires
  after 60 seconds.
- **No terminal** (for example a background job): the prompt fails fast instead of hanging. For
  unattended use, `KPSECRET_PASSWORD_FD` reads the master password from a file descriptor,
  which means you have to store that password somewhere.
- **What's still visible on disk:** shell history (`history delete --contains <host>` in fish),
  `~/.ssh/config` `Host` blocks, and git remotes all show hostnames. `HashKnownHosts` hides
  names in `known_hosts` only from a casual reader, since IPs and guessable names can be
  brute-forced.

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
| `Permission denied (publickey)` with **no** password prompt | The wrapper wasn't used. `git config --show-origin core.sshCommand` should name `kpsecret.inc`. If it prints nothing, redo 2.6. For plain ssh, use `kssh`. |
| Two prompts on one `git push` | Either the remote has two URLs (by design, see 7), or `ssh.variant` is missing: `git config --show-origin ssh.variant`. |
| `cannot read the host map (Notes of entry 'ssh/hosts')` | The entry is missing or renamed. Create it (section 3) or set `KPSECRET_SSH_MAP_ENTRY`. |
| `ssh/hosts:<n>: expected 'pattern entry attachment'` | Line `n` of the map doesn't have exactly three fields. |
| `no vault key matches this host; using plain ssh` | No rule matches. Compare `ssh -G <dest> \| grep -E '^host(name)? '` with the map. |
| `no terminal for the password prompt` | It ran without a tty (cron, a background job). Run it from a terminal, or see `KPSECRET_PASSWORD_FD`. |
| `ssh-add failed ... (wrong passphrase?)` | The entry's Password doesn't match the key's passphrase. Fix it with `keepassxc-cli edit -p "$DB" ssh/<name>`. |
| `path ... too long for Unix domain socket` | `$TMPDIR` is too long for the agent socket (a limit of about 108 bytes). Use a shorter `TMPDIR`. |
| `ssh-agent`: `Couldn't prepare agent socket` | OpenSSH 10 puts sockets under `~/.ssh/agent/`: `mkdir -p ~/.ssh/agent && chmod 700 ~/.ssh ~/.ssh/agent`. The wrappers aren't affected. |
| fish: `No matches for wildcard` | A `*` wasn't quoted, for example in the `includeIf` key. Wrap it in single quotes. |
| `kpsecret: command not found` | `~/.local/bin` isn't on `PATH` (2.4), or the symlinks are missing. |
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
| `KPSECRET_DB`            | database path (default `~/.local/share/kpsecret/termux.kdbx`)   |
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
cd ~/projects/kpsecret
npm install     # bats-core 1.13.0 (not in the Termux repo)
npm test        # shellcheck + bats
```

The integration tests use real `keepassxc-cli`, `ssh-keygen` and `ssh-agent` against throwaway
databases, with a fake `ssh` that records what it receives. One test wraps `keepassxc-cli`,
`ssh-add` and `head` in shims that log their argv and environment, and fails if the master
password, the key passphrase, or private key material shows up in either. A full run takes a
few minutes on a phone, because each test unlocks real databases.
