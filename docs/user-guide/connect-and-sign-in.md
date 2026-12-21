# Get connected

Hermes Fleet needs at least one Hermes gateway before it shows anything. The
first screen, **Connect to Hermes**, walks you through it.

## Pair with a link (recommended)

1. On the Hermes machine, ask for a pairing link. Either send `/fleet pair` to
   your Hermes agent in a private chat, or run `hermes fleet pair` in a
   terminal on that machine.
2. In the app, scan the QR code or paste the link.
3. The app shows a six-digit match code. Check that the same code shows on the
   Hermes side, then approve it there: send `/fleet approve <code>` in the
   chat, or answer `y` in the terminal.

Pairing links work once and expire after 10 minutes. If one expires, ask for a
new one.

Pairing needs the Hermes Fleet connector plugin on the gateway (version 0.3.0
today). See [What your gateway needs](gateway-requirements.md).

## Other ways in

- **Owner sign-in.** Sign in with the gateway owner's user name and password.
  The password is used once to enroll this phone and is not saved.
- **Older Telegram connector flow.** Still accepted for gateways set up that
  way. **Scan Pairing Code** also accepts invitation links.
- **Add a gateway by hand** (advanced). Enter the address and pick how the app
  signs in:

| Sign-in method | When to use it |
| --- | --- |
| None | The gateway needs no credential, for example on a private network you control. |
| Session Token | The gateway gave you a session token. |
| Bearer Token | The gateway takes a bearer token in the `Authorization` header. |
| Loopback Token | The gateway's local loopback token, for a gateway on the same network. |
| Username & Password | The gateway's own user name and password. |
| Sign in with OAuth | The gateway offers provider sign-in (it must advertise `native_pkce`). The app opens the system browser, you sign in there, and the app keeps the tokens in the Keychain. |

A gateway you paired with a link or owner sign-in uses a Fleet device
credential instead. You don't pick that one; pairing sets it up.

To add more gateways later, use **Settings › Connect Another Server**.

## The server key check

The first time the app connects to a gateway over HTTPS, it shows the server's
key fingerprint (SHA-256 of its public key) and asks before it trusts it. Tap
**Trust This Key** if it matches what you expect.

If the key changes later, the app refuses to connect and says so. This is what
you want if someone is in the middle. If you changed the certificate yourself,
remove the saved key from that gateway's settings and trust the new one.

## When a gateway drops

If a connection fails, the app retries quickly for about two and a half
minutes. After that, while the app is open, it keeps checking every 30
seconds, so a gateway that comes back reconnects by itself. Failures that need
you (a wrong password, a changed server key, the gateway closing the
connection on purpose) are not retried. **Retry Connection** always starts a
fresh attempt.

## Removing a gateway

Removing a gateway only affects this phone. It deletes the gateway's saved
credentials and everything the app cached for it (transcripts, drafts, health
data, launch cache). Nothing is deleted on the gateway.
