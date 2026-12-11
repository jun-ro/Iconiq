# Sync setup: your computer (Tailscale) or Google Drive

Iconiq copies finished lectures from your phone to one other place. It never copies
anything back, and deleting a lecture on your phone never deletes its copy.
Pick **one** route in Iconiq → Settings → Sync.

## Route 1: your own computer, over Tailscale (recommended)

End result: lectures appear as readable folders on your computer — `transcript.txt`,
`notes.md`, `session.json`, plus stills and the video.

1. On your computer, install [Tailscale](https://tailscale.com/download), sign in,
   and leave it turned on.
2. On your iPhone, install the Tailscale app, sign in to the **same** account, and
   turn its VPN switch on.
3. In the [Tailscale DNS settings](https://login.tailscale.com/admin/dns), turn on **MagicDNS** and
   **HTTPS Certificates**. The setup script tells you if this is still off.
4. On your computer, open Windows PowerShell in this repository's `scripts/tailscale-sync` folder and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\setup.ps1
   ```

   It shows what it will do and changes nothing until you type `YES`. It needs no administrator rights.
   The folder is shared only with your own Tailscale devices, never with the public internet, and other
   Tailscale settings stay as they are.
5. At the end it prints an address, a username and a password. In Iconiq, open Settings, Sync, Tailscale
   and enter them. Tap **Test**.

After that, syncing happens by itself when a lecture finishes and when you open the
app (on Wi-Fi, if you left that setting on). Keep the computer on, signed in, and
with Tailscale running — that computer is the server.

To undo all of this later, run `uninstall.ps1` in the same folder. Your lecture
files stay where they are.

## Route 2: Google Drive

Nothing to install on a computer. Iconiq creates one folder in your Drive called
`Iconiq` and puts one folder per lecture inside it.

1. Iconiq needs **your own** Google client ID, which is free. In the
   [Google Cloud Console](https://console.cloud.google.com) create a project, enable the Google Drive API, and
   create an OAuth client ID of type **iOS**. Use the app's bundle ID, which your sideloading tool may have
   changed. Paste the client ID into Iconiq's sync settings.
2. In Iconiq → Settings → Sync → Google Drive, tap **Connect Google Drive** and
   sign in in the system browser sheet. Approve access to files Iconiq creates.
   That is the only permission it asks for.
3. Tap **Test**, then **Sync now** to check everything arrived in Drive.

If sync later asks you to sign in again, your Google sign-in has expired — tap
**Connect Google Drive** once more. This can happen if the Google project behind
your client ID is left in "Testing" publishing status (refresh tokens then expire
after 7 days); set the consent screen publishing status to **In production** in the
Google Cloud Console to avoid it.

## Troubleshooting

- **Test says it cannot reach the computer.** Check that the computer is on,
  Tailscale is running on both devices, and the Tailscale VPN switch is on on the
  phone. Copy the address from the setup script again — it must start with `https://`.
- **Test says the password is wrong.** Re-run `setup.ps1` on the computer and copy
  the password it prints at the end into Iconiq.
- **Sync waits for Wi-Fi.** That is the Wi-Fi-only setting. Turn it off in
  Settings → Sync if you want syncing over mobile data too.
- **Google sign-in fails immediately.** You probably have not set your own client ID
  yet (step 1 of Route 2), or the consent screen is still in Testing status.

## Good to know

- Sync only copies. Nothing on your computer or in Drive is ever deleted by Iconiq.
- Only finished lectures sync — a lecture still recording is left alone.
- If a sync is interrupted (phone leaves Wi-Fi, computer sleeps), the next sync
  sends only what is still missing.
