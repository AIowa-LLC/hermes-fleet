# Terminal (build 104)

Terminal opens an SSH shell on the machine a gateway runs on. Open a gateway
from **Fleet**, then tap **Terminal** in Gateway Detail.

## First-time setup

1. The host name is filled in from the gateway. Check the port (22 by
   default) and enter the user name to sign in as.
2. Tap **Copy Key**. This copies a line like
   `ssh-ed25519 AAAA... hermes-fleet`.
3. On that machine, add the line to `~/.ssh/authorized_keys` for that user.
4. Connect. The first time, the app shows the server's key fingerprint and
   asks before it trusts it.

The app makes the key on your phone the first time you open Terminal. It is
kept in the Keychain, never leaves the phone, and is not in backups. There
is one key per phone, used for every gateway. Passwords are never asked for
or saved.

Host, port and user name are remembered for each gateway.

## If the server's key changes

The app refuses to connect and says the key changed. If you know why (you
reinstalled the machine or changed its SSH keys), tap **Forget the Saved
Server Key** and connect again to trust the new key.

## What it does and doesn't do

- A full terminal (xterm-256color). The session ends when you close the
  screen.
- The connection attempt gives up after 15 seconds.
- No password sign-in, file transfer (SFTP), port forwarding, agent
  forwarding or tabs.
- Programs on the server can't read or write your clipboard or open links.
