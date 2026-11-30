# Getting through App Review

A reviewer has no account and no server, so they need a way in that asks for neither. Use the
same steps for every submission.

## Review notes

Paste this into App Review Information > Notes in App Store Connect:

> This is a mail client for servers that speak the open DMCN protocol. An account is made on a
> server the person chooses, and its keys stay on the device, so there is no username and
> password to give you.
>
> To see the whole app without an account: on the first screen, tap "Explore with sample mail".
> It opens an account held in memory with mail in every state, plus folders, labels, contacts,
> sent mail and a draft. It talks to no server, so sending is switched off there.
>
> The app has no purchases and does not create accounts. An account is made on the server's
> own site, and its keys are brought to the phone as a backup file.

Leave "Sign-in required" unticked: the sample mail needs no sign-in.

## The pages and answers App Store Connect asks for

- **Support URL:** `https://dmcn.dev/app/`
- **Privacy Policy URL:** `https://dmcn.dev/app/privacy/`
- **App Privacy:** "Data Not Collected". The app sends nothing to its publisher. What it sends
  goes to the mail server the person signs in to, and the privacy page says what that is.

Both pages are in open-dmcn, under `site/content/` (`app.md` and `app-privacy.md`).

## What to check before submitting

- On a device with no accounts, a release build shows **Explore with sample mail** on the first
  screen. The button is hidden once the device holds an account.
- `App/Resources/PrivacyInfo.xcprivacy` still matches the code. `make test` only checks that
  the file is there and in the app target. It declares user defaults (the list of accounts on
  this device and a few settings), no tracking and nothing collected. A new use of a
  required-reason API, or anything the app starts to send to its developer, has to be added
  to it and to the privacy answers in App Store Connect.
- The privacy page still matches the app. Each of these is a statement on it that a change
  here can make false:
  - the app talks only to the server typed in at set-up, except for pictures from the
    internet when the person has turned them on for senders they trust;
  - the keys are in the keychain for this device only, and are not synced to iCloud;
  - the block list stays on the phone;
  - folders, labels, contacts, drafts and settings reach the server sealed, or stay on the
    phone as plain files where the server keeps no storage for them;
  - removing an account deletes its keys and everything stored for it, and leaves the
    device key;
  - the page says nothing about links, because the app does not open them. When it does,
    the page needs a line saying where a tapped link goes.
- Account creation is still switched off (`SignedOutFlow.offersAccountCreation`), or the app
  can delete an account. An app that can make an account must be able to delete it, and the
  review notes above say this one makes none.
