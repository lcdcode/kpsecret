# kpsecret

Read passwords, tokens and SSH keys from a KeePassXC database in shell scripts. It asks for
the master password on every call, and there is no unlock cache or daemon.

```sh
token=$(kpsecret get web/github-token)               # Password attribute
user=$(kpsecret get web/github-token UserName)       # any attribute
kpsecret ssh-add ssh/github id_ed25519 300           # key into ssh-agent for 5 minutes
kpsecret ls                                          # list entries
```

## Setup

1. `pkg install keepassxc` (provides `keepassxc-cli`).
2. Put `bin/` on your `PATH`, or symlink `bin/kpsecret` into it. The askpass helper is found
   next to the real script.
3. **Use a dedicated database, not your main vault.** In desktop KeePassXC, create a `Termux`
   group and export it with KeeShare (Database > KeeShare, then the group's *KeeShare* tab,
   type *Export*) to `termux.kdbx` with its own password. Sync that file to the phone (for
   example with Syncthing) and copy it to `~/.local/share/kpsecret/termux.kdbx`, or point
   `KPSECRET_DB` at it. Treat the phone copy as read-only.
4. Optional: add a key file and set `KPSECRET_KEYFILE`. Databases protected only by a key file
   (no password) aren't supported.

## SSH keys

Attach the private key file to an entry (the *Advanced* tab, or
`keepassxc-cli attachment-import`). If the key has a passphrase, put it in the entry's
**Password** field. `kpsecret ssh-add` asks for the master password once, then loads the key
with `ssh-add -t <ttl> -`, so the key never touches disk. The passphrase goes to ssh-add through a
one-shot `SSH_ASKPASS` helper that reads it from a FIFO in a private temp dir. A wrong
passphrase fails at once instead of re-prompting.

OpenSSH 10 creates agent sockets under `~/.ssh/agent/`. Start an agent with
`eval "$(ssh-agent -s)"`.

## git over SSH

`kpsecret-ssh <entry> <attachment> <ssh args...>` is meant for `core.sshCommand`. For each
connection it starts a throwaway `ssh-agent` and loads the key (you get one master-password
prompt). It then runs `ssh`, and kills the agent when ssh exits. Nothing persists between
pushes. Scope it to GitHub remotes with a conditional include:

```ini
# ~/.gitconfig
[includeIf "hasconfig:remote.*.url:git@github.com:*/**"]
   path = ~/.config/git/github-kpsecret.inc

# ~/.config/git/github-kpsecret.inc
[core]
   sshCommand = kpsecret-ssh ssh/github id_ed25519
```

Without a terminal (for example a background fetch), the prompt fails fast instead of hanging.

## Environment

| Variable               | Purpose                                                      |
|------------------------|--------------------------------------------------------------|
| `KPSECRET_DB`          | database path (default `~/.local/share/kpsecret/termux.kdbx`) |
| `KPSECRET_KEYFILE`     | key file for the database                                    |
| `KPSECRET_PASSWORD_FD` | read the master password from this fd (0-8) instead of `/dev/tty` |
| `KPSECRET_ASKPASS`     | override the path of the askpass helper                      |

## Handling secrets in your scripts

- Command-line arguments and environment variables are readable by every process running as
  your uid (`/proc/<pid>/cmdline`, `/proc/<pid>/environ`), and that includes AI coding agents.
  Pass secrets through stdin or pipes, for example
  `kpsecret get registry/ghcr | docker login ghcr.io -u me --password-stdin`, or `curl --config -` with a
  `header = "Authorization: Bearer ..."` line on stdin.
- Avoid `export TOKEN=$(kpsecret get ...)`, because every child process inherits it.
- kpsecret limits exposure but can't stop a same-uid attacker. Such a process could read shell
  memory or race the FIFO while a call is running.
- The master password prompt reads from `/dev/tty`, so it works even when stdin is a pipe.

## Tests

```sh
npm install     # bats-core 1.13.0 (not in the Termux repo)
npm test        # shellcheck + bats
```

The integration tests use real `keepassxc-cli`, `ssh-keygen` and `ssh-agent` against throwaway
databases. One test wraps `keepassxc-cli`, `ssh-add` and `head` in shims that log their argv
and environment, and fails if the master password, the key passphrase, or private key
material shows up in either.
