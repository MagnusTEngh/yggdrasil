---
what: How to join with an invitation, log in, and what to do when a name doesn't open or you can't log in
when: you got an invitation, use a new device, or an address of Yggdrasil doesn't open
---

# Join Yggdrasil

!!! warning "Only runs on the test cluster so far"
    Nobody can join yet. The steps in Tailscale come from its documentation and haven't been tried with Yggdrasil.

You need two links from the platform admin: one for Tailscale, which lets your devices reach Yggdrasil, and an invitation, which makes your account. `<domain>` below is the address in your invitation.

## Join

1. **Install Tailscale** from [tailscale.com/download](https://tailscale.com/download) on each device that you want to use, and make a free account. Use the same account on all of them.
2. **Open the Tailscale link** and accept it. This is needed once, not on each device.
3. **Turn Tailscale on**, and open the invitation in your browser. It works once, and for 48 hours.
4. **Fill in the page.** Choose a username, and how you want to log in:
    - **With a passkey:** your finger, your face or the code of your device. There is nothing to remember, and nobody can trick you into giving it away. Your device or password manager keeps it.
    - **With a password:** at least 8 characters, and not an easy one to guess.
5. You see your homepage, with the apps that you may open. Bookmark `https://login.<domain>`.

The platform admin sees your name, username, email address and when you log in. Some apps get your name and email address too.

## Log in

Open `https://login.<domain>`, or the address of an app. Tailscale must be on.

- **With a password:** type your username or email address, and then the password.
- **With a passkey:** choose **Use a security key** below the login button. Your device then asks for the passkey.

To add a passkey later, open the settings with the gear at the top of your homepage, and choose **Credentials** and **Enroll**. From then on, you log in with only the passkey, or with the password and the passkey. You can add one on each device.

Tailscale asks you to log in again on each device every 180 days.

## When a name doesn't open

First check that Tailscale is on, and that you accepted the link with the account that this device uses. Then try the same address on mobile data, with Tailscale on.

- **It opens on mobile data, but not on your Wi-Fi.** The router probably blocks it. Tell Tailscale to look up names itself, which covers all your devices:
    1. Open the [DNS page](https://login.tailscale.com/admin/dns) of your own Tailscale account.
    2. Under **Nameservers**, choose **Add nameserver** and pick a public one, such as Cloudflare or Quad9.
    3. Turn on **Override DNS servers**.
    4. Turn Tailscale off and on again on your device.
- **It opens nowhere, or you can't change that setting.** Tailscale may have given you another address than everyone else. Tell the platform admin, who can fix it on their side.

If you can't install Tailscale on a device, you can't use Yggdrasil there. There are no exceptions.

## When you can't get in

| What you see | What to do |
| --- | --- |
| This invitation doesn't work, or no longer | It was used, or is older than 48 hours. Ask for a new one |
| Your username or email address is already in use | You may have joined before, so try to [log in](#log-in). Otherwise choose another username |
| Something went wrong while you made the passkey | Try again on the same page. If you closed it, ask for a new invitation |
| You forgot your password, or lost the device with your passkey | Ask the platform admin |
| An app is missing on your homepage | Ask the platform admin. After a change, it can take a minute |
