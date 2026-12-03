# Parity with the web client

The app aims to match the reference web client (`cmd/dmcnd/web` in open-dmcn) in features and
design, on a phone. This is what's there, what isn't, and where it differs on purpose. Update it
when either side changes.

## Design

Colours, type scale, spacing, 4-point corners and the icon set are the web's, value for value
(`App/Shared/DesignSystem/`, from `tokens.css` and `Icon.tsx`). Layout follows the web's phone
layout: top bar, drawer, list, reader, floating Compose, full-screen composer.

Native on purpose: HTML mail wider than the view is scaled to fit, as Apple Mail does, rather than cut off. Sheets are the system's, with its rounded corners rather than the web's 4-point
ones. Swipe actions come from `List`, so they look like iOS's rather than the web's
hand-built ones. Text follows Dynamic Type, which the web can't. The reader has an edge swipe back. The launch screen is the app icon on the page colour, which follows the system's light or dark setting even when the app's theme says otherwise, because iOS draws it before any of the app runs.

## Features

| Area | Web | App |
|---|---|---|
| Set up, choose an account, import a backup | Yes | Yes |
| Create an account | Yes | Built, switched off (`SignedOutFlow.offersAccountCreation`) until the app can also delete an account |
| Ask for a mailbox (petition) | Yes | Built, switched off with account creation |
| Protect keys | Passkey or passphrase | Face ID/passcode or passphrase |
| Open a backup made with a generated passcode | Yes | Yes (`Passcode`, `BackupFile`). The import form asks for a passcode or a passphrase, as the file needs |
| Export the key under a generated passcode | Yes, the only kind it writes, after unlocking the keys again | Yes, the only kind it writes (`AppModel.exportKey`). The keys are already unlocked, so nothing more is asked |
| Open a passkey-wrapped backup | Yes | No: needs WebAuthn. The app says so |
| Lock after leaving | Yes | Yes, same 2 minutes |
| Several accounts open at once | Yes | One open at a time, several unlocked: switching to an unlocked account asks for nothing |
| Devices: this device's proof on each mailbox request | Yes | Yes |
| Devices: the proof on each send | Yes | Yes |
| Devices: joining a mailbox as its first device | Yes | Yes (`AppModel.claimsFirstDevice`) |
| Devices: asking a device already on the account to approve this one | Yes | Yes, for a device that already holds the account's keys (`WebHostClient+Pairing.swift`). The mail list shows the code and opens once it's approved. It doesn't yet bring an account onto a device that has no keys |
| Devices: the device list and removing a device | Yes | Yes, in Privacy & security (`DevicesModel`) |
| Devices: approving a device that asks to pair | Yes, after unlocking the keys again | Yes, with the last four digits typed in. The keys are already unlocked, so nothing more is asked |
| Devices: joining with no other device left (recovery), and the notice other devices get | Yes | Yes. A device whose key was removed long ago asks again under a new key, which the web does not |
| Shared device unlock | Yes | No |
| Inbox, Starred, Sent, Drafts, Archive, Deleted, folders, labels | Yes | Yes |
| Unread, star, archive, delete, restore, delete for good | Yes | Yes |
| Choose several messages: read or unread, archive, move, label, delete, restore | No | Yes (`MailSession`, Selecting). Not in Sent, where the relay refuses flags. Moving them asks about their senders once, as filing one message does, unless that question is off in Settings |
| Search, operators, on-device index | Yes | Yes |
| Checks strip, trust gate, block, trust, key-change handling | Yes | Yes, stricter (see below) |
| HTML mail, remote images opt-in | Yes | Yes, in a locked-down web view |
| Links in HTML mail | Open in a new tab | The address is shown in full first, then it opens in the browser (`MessageLink`). A phone has no hover to show where a link goes. Only web links open; a `mailto:` address is offered to copy, and every other kind is refused |
| Links in plain text mail | Not linked | Not linked |
| Attachments, View source | Yes | Yes |
| Compose, reply, reply all, attachments, drafts, signature | Yes | Yes |
| Recipient review, key-change warnings, add to contacts | Yes | Yes |
| Forward | No | Yes, an addition |
| Swipe to file or label, sender rules | No | Yes, an addition. The rules sync, but only the app applies them: mail that arrives while only the web is open stays in the Inbox until the app next checks |
| Undo after delete, archive or moving to a folder | No | Yes, an addition: a short banner with Undo. Undoing a move also puts the sender's rule back as it was |
| Reorder folders and labels | No | Yes, an addition: press and hold, then drag, in the menu or in Settings. The order is saved in the shared labels document |
| Swipe in from the left edge to open the menu | No | Yes, an addition (iOS 18 and later) |
| Inbox unread count | Counts unread mail in folders too | Counts only mail in the Inbox, so filed mail doesn't keep the number up |
| Unread count beside each folder | No | Yes (`MailView.unreadByFolder`), so mail a rule files is still noticed |
| Open on a chosen folder | No: opens the Inbox | Yes, chosen per device in Settings, Organise (`MailSession.setStartFolder`) |
| Rich text composing | Yes | No: plain text only, and drafts resume as plain text |
| Contacts, pins | Yes | Yes |
| Contacts' pin-disagreement alert | Yes | Kit only, no icon yet |
| Settings: signature, labels, folders, theme, keep deleted, remote images, backup, blocked senders | Yes | Yes |
| Settings: density, change passphrase, block a whole domain | Yes | No |
| Mailbox export | Yes | No |
| Key rotation, forwarding settings | Yes | No |
| Push notifications | Yes | No: waiting on who runs the push gateway |
| Tablet layout | Desktop layout | No: iPhone only for now, upright only. iPad and landscape come later |

## Where the app is deliberately stricter

The reader follows SPEC_CORE §3 where the web doesn't. `ReaderPolicy.swift` lists each of these:

- A message whose key differs from the directory's is never shown as coming from the address it names.
  Its text, and its HTML and files after a confirmed warning, are the owner's to open in both.
- What's attached to a disowned message isn't believed. The web still reads a stapled attestation.
- Your own mail needs your account's key, not just your address.
- A verified delivery receipt doesn't open bridged mail.
- Nothing is decided, or unlocked, until the directory has answered.

## Known limits that come from the server

- Flags on a Sent row are refused (`flags/sent:<id>` isn't a valid key), so starring or deleting
  from Sent fails. The app says so; the web fails silently.
- The blocklist is per device on the reference server.
- Listing the personal store past its first page fails on the reference server.
