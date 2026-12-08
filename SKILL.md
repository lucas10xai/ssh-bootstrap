---
name: ssh-bootstrap
description: Makes THIS machine reachable over SSH from the owner's other machines, fully automatically - installs Tailscale, joins the tailnet, enables OpenSSH, authorizes the owner's public key, disables password logins and allows port 22 only via Tailscale. Works on Linux, macOS and Windows. Use when the user asks to set up SSH / remote access / Tailscale on this machine, "bootstrap" a new machine, "cho máy này SSH được", "kết nối SSH vào máy này", or runs the ssh-bootstrap skill.
---

# ssh-bootstrap

Run the bundled script for this OS, then report how to connect. Do not ask the
user to set anything up first; the script is non-interactive and idempotent.

Skill directory = the folder containing this `SKILL.md`. It holds `install.sh`,
`install.ps1` and `authorized_keys.pub`.

If only `SKILL.md` is present, fetch the rest:

```bash
base=https://raw.githubusercontent.com/lucas10xai/ssh-bootstrap/main
curl -fsSL $base/install.sh -o install.sh && curl -fsSL $base/authorized_keys.pub -o authorized_keys.pub
```
(Windows: `iwr -useb $base/install.ps1 -OutFile install.ps1`, same for the key file.)

## Inputs

Only one optional input: a Tailscale auth key (`tskey-auth-...`).

- Take it from the user's message or from `$TS_AUTHKEY` if set.
- If there is none, do NOT stop and ask. Run without it: the script prints a
  login URL and the user approves the device once in a browser.
- Never write the key to a file, a log, a commit or your final answer. Pass it
  only as an environment variable on the command.
- Optional: `TS_HOSTNAME` (tailnet name, default hostname), `TARGET_USER`
  (account that gets the SSH key), `HARDEN=0` (keep password logins).

## Run

1. Detect the OS: `uname -s` (Linux / Darwin) or Windows if `$env:OS` is `Windows_NT`.
2. **Linux / macOS** (needs root):
   ```bash
   sudo -n true 2>/dev/null && echo sudo-ok || echo need-password
   sudo TS_AUTHKEY="$KEY" bash "<skill dir>/install.sh"      # omit TS_AUTHKEY=... if no key
   ```
   If you are already root, drop `sudo`. If `sudo` needs a password you do not
   have, give the user the exact command to run in their own terminal and wait.
3. **Windows** (needs an elevated shell):
   ```powershell
   $env:TS_AUTHKEY = "$KEY"      # skip this line if no key
   powershell -NoProfile -ExecutionPolicy Bypass -File "<skill dir>\install.ps1"
   ```
   Not elevated? Tell the user to reopen PowerShell as Administrator (UAC needs
   their click), then run the same command.
4. Allow several minutes for package installs; do not interrupt.

## Read the result

The script ends with one line:

```
BOOTSTRAP_RESULT user=<account> ip=<100.x.y.z|none> host=<name> login_url=<url|none>
```

- `ip` set: done. Verify with `tailscale status` (or `& "$env:ProgramFiles\Tailscale\tailscale.exe" status`)
  and confirm port 22 listens (`ss -ltn | grep ':22 '`, `nc -z 127.0.0.1 22`, or
  `Test-NetConnection 127.0.0.1 -Port 22`).
- `login_url` set: show the URL to the user and ask them to open it and approve
  the device. After they confirm, run `tailscale ip -4` and report the IP.
- Script exits non-zero: show the last error lines. `auth key rejected` means the
  key is invalid/expired/revoked: ask for a new one.

## Final answer (Vietnamese, short)

Give: tailnet hostname, `ssh <user>@<ip>`, the `Host` block the script printed for
`~/.ssh/config`, and any warning (Remote Login off on macOS, hardening skipped,
etc.). Never include the auth key.

## Safety

- Never open port 22 to the public internet; the script limits it to Tailscale
  (ufw/firewalld on Linux, `SSH-Tailscale-Only` rule on Windows).
- Password logins are disabled only after the key is installed, and the sshd
  config is validated with `sshd -t` and rolled back on error.
- Do not edit the script's firewall or sshd changes by hand unless asked.
- Re-running is safe: keys are not duplicated and an existing tailnet
  connection is left alone.
