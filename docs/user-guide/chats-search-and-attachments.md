# Chats, search and attachments

## Chats

**Chats** lists your ordinary conversations across every gateway, newest
activity first. Scheduled runs and messages from other messaging apps live on
their own screens, so they don't show up twice here. A dot marks chats with
something you haven't read on this phone.

- Start a chat with the compose button, or with `/new` inside a chat. `/new`
  always opens a clean, empty chat.
- What you type but don't send is kept per chat on this phone and comes back
  when you reopen it. It is cleared once the message sends. A failed send
  keeps it.
- Replies stream in as the agent writes, with tool activity shown inline. Code
  blocks have a **Copy** button.
- The gauge button next to the message field sets how hard this chat's agent
  thinks, from None to Ultra (eight steps). It applies to this chat only.

### Long chats

Build 104 opens very long chats quickly. It loads the most recent messages
first and shows **Load earlier** at the top for the rest. This needs a
gateway that offers `GET /api/sessions/{id}/messages`. Older gateways still
work, using the slower full load.

Build 103 has a known problem here: some long chats show only "Reasoning" rows
(issue #238). Build 104 fixes it.

## Search every gateway (build 104)

Type at least two characters in the Chats search field. The app filters the
chats already on screen, and also asks every connected gateway to search
titles and message text. Matches you don't already have open show under
**On your gateways**, up to 20 per gateway, and open in their bot.

If a gateway can't search, the results say so, for example "Searched 2 of 3
gateways". A gateway that didn't answer is never shown as "no matches".

Your search text goes to each connected gateway, because that is where your
chats are stored. The app doesn't log it.

The gateway needs `GET /api/sessions/search`. See
[What your gateway needs](gateway-requirements.md).

## Attachments

Tap **+** in the message field to add something to your next message.

| Choice | What gets sent | Notes |
| --- | --- | --- |
| Photo… | A photo from your library | Shows a thumbnail before you send. Tap to view full screen. |
| File or PDF… | A file from Files | PDFs, Office and iWork files and text files open in a preview first. |
| Take Photo… (build 104) | A JPEG, resized so its long side is 2,048 pixels | Only on devices with a camera. Not saved to your photo library. |
| Scan Document… (build 104) | One PDF of all the pages you scanned | Up to 25 pages. A longer scan keeps the first 25 and tells you. |
| Voice Note… (build 104) | An audio file, up to 5 minutes | The app also writes a transcript into the message field, made on the phone, for you to check before sending. The audio itself is sent to the gateway. |

Each attachment can be up to 10 MB. Some file types (SVG, icons, archives)
can't be previewed, and the app says so instead of showing a blank screen.

Images that an agent generates appear inline in the chat, and every image the
app has seen is kept under **Artifacts** in the drawer.
