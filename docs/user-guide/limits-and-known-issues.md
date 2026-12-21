# Limits and known issues

Last checked against `main` at build 104 on 2026-12-21. Open issues are tracked
on GitHub.

## Not available yet

- **Push notifications.** Notifications only come from the app while it is
  connected, which with App Lock on means while it's open. Push code is in
  build 104 but hidden: it needs a self-hosted relay and the Fleet Live
  Reporting 0.3.0 release, and neither is offered.
- **App Store.** The app is in public TestFlight only.
- **Web links.** Only `hermes-fleet://` links open the app. Links to the
  website don't.
- **Live Activities, a share extension, exporting a chat, Control Center
  controls.** None of these exist yet.
- **Languages.** English only.
- **Terminal:** no passwords, file transfer, forwarding or tabs.

## Known issues

| Issue | Affects | Status |
| --- | --- | --- |
| Long chats show only "Reasoning" rows ([#238](https://github.com/AIowa-LLC/hermes-fleet/issues/238)) | Build 103 | Fixed on `main` by #231, ships in build 104 |
| The Live Ops setup link points to a `fleet-liveops-v0.3.0` release that isn't published (only v0.2.0 is) | All builds since the link changed | Open. Publish the 0.3.0 bundle or point the link at v0.2.0 |
| Search, Load earlier and push don't work through connector 0.3.0 (code reading, not yet tested live) | Connector-paired gateways, build 104 | Open. Needs the connector's route list widened |
| The connector's `/pair` web page opens the Dev app's link scheme first | Connector 0.3.0 | Open. The page has a second link for the store app |
| Approval notifications only arrive while the app is open when App Lock is on | All builds with local notifications | By design until push ships |
| Hands-free voice with the phone locked and no CarPlay has not been checked on a device. With App Lock on, the app closes its gateway connections in the background, so replies may stop | Build 104 | Needs a device check |
| Projects never appears for connector-paired gateways, because the pairing invite carries no capability list ([#220](https://github.com/AIowa-LLC/hermes-fleet/issues/220)) | Connector 0.3.0 | Open |
| `hermes fleet pair` can say "the connector isn't running" with no guided way to fix it ([#211](https://github.com/AIowa-LLC/hermes-fleet/issues/211)) | Connector pairing | Open |
| Some chats stop refreshing and don't reconnect after Retry ([#212](https://github.com/AIowa-LLC/hermes-fleet/issues/212)) | Reported on build 99 | Open. Automatic reconnect was reworked in #222 (build 103); needs a recheck |
| A chat started in Hermes Desktop can stay owned by Desktop and refuse a phone prompt ([#55](https://github.com/AIowa-LLC/hermes-fleet/issues/55)) | All builds | Open |
| Chats pinned in Hermes Desktop don't show as pinned in the app; pins are kept per device ([#229](https://github.com/AIowa-LLC/hermes-fleet/issues/229)) | All builds | Open |
| OAuth-only gateways ([#61](https://github.com/AIowa-LLC/hermes-fleet/issues/61)) | Build 103 and later | OAuth sign-in shipped in #201. The issue stays open until it is tested on a live staging gateway |

## Behavior that is on purpose

- Removing a gateway deletes only this phone's copy of its data.
- Unknown counts show as unknown, never as zero.
- A request the agent withdraws is never recorded as a denial.
- Deny never asks for Face ID. Approve always does.

Fixed and already in build 103: the HTTP warning for encrypted tunnel
addresses ([#62](https://github.com/AIowa-LLC/hermes-fleet/issues/62)) and file
protection for the app's database side files ([#82](https://github.com/AIowa-LLC/hermes-fleet/issues/82)).
