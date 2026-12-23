# droplet agent (Linux and macOS)

Lets your phone and other devices control a Linux computer or a Mac through droplet:
mouse and keyboard, the presentation remote, media playback and volume,
locking, screenshots and clipboard sync. The protocol is
[docs/remote.md](../docs/remote.md).

It's a **mesh peer** ([docs/mesh.md](../docs/mesh.md)): your devices pair
with it with a four-digit code and talk to it directly. Chat, files,
ringing, clipboard and remote control all go device to device. There's
nothing else to set up (an optional hub, for advanced setups, is at the end:
[Optional: a hub](#optional-a-hub)).

## Install

On the computer, run:

```sh
curl -fsSL https://github.com/Ferinmtk/droplet/releases/latest/download/install-agent.sh | sh
```

Then pair it with your phone: open droplet on the phone, tap **Pair a
device** and pick this computer. Both screens show the same four digits;
accept on the computer in [Droplet's window](#droplets-window) or the tray
(or run `droplet-agent pair`). Other computers pair from the window's
**Pair a device**, or with `droplet-agent pair <name>` (see [the mesh](#the-mesh-talking-to-your-devices-directly)).
An iPhone: open Droplet, click **Pair an iPhone** and scan the code (see
[an iPhone](#an-iphone-experimental)).

The installer needs no sudo. It:

- downloads the agent from droplet's latest GitHub release and checks it
  against the release's `SHA256SUMS.txt` (only its dependencies,
  `websockets`, `jeepney`, `zeroconf` and `cryptography`, and the iPhone
  link's, about 13 MB, come from PyPI),
- creates a Python virtual environment in `~/.local/share/droplet-agent`,
  and links `droplet-agent` into `~/.local/bin`,
- installs and starts a systemd user service, `droplet-agent.service`, which
  starts with your desktop session (`--no-service` leaves it out),
- puts droplet in the system tray, now and with every desktop session
  (`--no-tray` leaves it out), and **Droplet** in the app menu,
- run from a desktop session, installs [Droplet's window](#droplets-window)
  (PySide6, about 80 MB from PyPI; `--no-app` leaves it out). If it can't
  be installed, everything else works without it,
- prints `droplet-agent doctor`'s advice.

Running it again upgrades the agent and keeps your settings and pairings.
`--release v1.2.0` installs a given release instead of the latest, and
`--wheel FILE` (a path or URL) a wheel you have.

Needs Python 3.9 or newer, with `venv` (on Debian and Ubuntu:
`sudo apt install python3-venv`), and curl or wget.

On a Mac it's the same command: see [On a Mac](#on-a-mac).

## The mesh: talking to your devices directly

Each agent has its own key and certificate (made the first time it runs,
kept in `~/.config/droplet-agent/mesh/`, owner-only), and listens on port
**1739** (or the next free one up to 1749). It announces itself on the LAN
over mDNS (`_droplet-peer._tcp`).

**Who it trusts:**

- **Devices you pair with directly**: your phone, your other computers, a
  friend's laptop:

  ```sh
  droplet-agent peers              # who's around, and who's trusted
  droplet-agent pair beta          # its name, id, or address[:port]
  ```

  Both screens show the same four-digit code. On the other computer:

  ```sh
  droplet-agent pair               # shows who's asking, and the code; answer y
  droplet-agent pair --accept      # or answer straight away (--deny to refuse)
  ```

  The agent also shows a desktop notification when someone asks. Answer
  only if the codes match: that's what proves nobody is in the middle.
  Each side is then asked **"Is beta your device, or someone else's?"**
  (`own` or `other`; `--own` / `--other` answer it up front, and a script
  that can't be asked gets `own`, as before). See
  [your devices and someone else's](#your-devices-and-someone-elses).
  `droplet-agent unpair beta` undoes it, on both sides if the other is
  reachable.

**Sending**, from scripts or the terminal (the agent must be running):

| command | what it does |
|---|---|
| `droplet-agent text beta "on my way"` | a chat message |
| `droplet-agent send-file beta photo.jpg …` | files; they land in the other computer's `~/Downloads/droplet` |
| `droplet-agent ring beta` | rings it (`--stop` to stop) |
| `droplet-agent clip beta` | sends this computer's clipboard (`--text '…'` to send some text instead) |
| `droplet-agent send beta '{"t":"input","ev":[{"k":"key","key":"ArrowRight"}]}'` | one `input`, `media` or `cmd` message (docs/remote.md) |

Each says how it went: directly over the LAN, or directly over Tailscale.

**From the file manager** (Linux): right-click files and pick **Send with
Droplet**, then a device (or **All my devices**). It's there in Dolphin
(KDE), Files (GNOME), Nemo (Cinnamon) and Caja (MATE; in the last three it's
under Scripts). The agent keeps the list to your paired devices that take
files. A notification says when the files are on their way and when
they've arrived. `"file_manager_menus": false` in the config takes it out.

When the other device can't be reached (it's off, say), chat and files
wait in the **outbox** (`~/.local/share/droplet-agent/mesh/outbox.json`)
and go out as soon as the device is back, in order. A file waits
where it is, so don't delete or change it before it's sent. Remote
control, ringing and the clipboard are never queued: an hour late, they'd
be wrong.

A big file that stops part-way (Wi-Fi dropped, one side restarted) carries
on from where it stopped the next time.

**Receiving** needs nothing: messages from trusted devices show as desktop
notifications (and are kept in `~/.local/share/droplet-agent/mesh/chat.jsonl`),
files land in `~/Downloads/droplet` (never overwriting anything), a ring
plays the incoming-call sound, and remote control, media, lock, screenshot
and clipboard all work. A screenshot goes
back to whoever asked, the way the request came.

**The firewall.** Other devices must be able to reach the mesh port. On
Fedora (firewalld), `droplet-agent doctor` says so and gives the command:

```sh
sudo firewall-cmd --permanent --add-port=1739-1749/tcp && sudo firewall-cmd --reload
```

### Your devices and someone else's

A device you pair with is either **yours** or **someone else's** (a
deskmate's laptop, a friend's phone), and that sets what it may do:

| | your device | someone else's |
|---|---|---|
| `files`: send and receive files | on | on |
| `chat`: messages | on | on |
| `clipboard`: clipboard sync, and a clipboard sent on purpose | on | off |
| `notify`: notifications mirrored | on | off |
| `control`: it may use this computer's mouse and keyboard, media, lock, screenshots, presentation remote | on | off |
| `ring`: it may ring this computer | on | on |
| `access`: SMS, browsing files, commands, where a device offers them | on | off |

Every switch can be changed any time, and any device can be **paused**:
nothing goes to it and nothing from it is taken until you resume it (what
you send it meanwhile waits in the outbox). **Pause everything** does that
for every device at once, while you present, say.

```sh
droplet-agent allow beta clipboard on   # one switch (files, chat, clipboard, notify, control, ring, access)
droplet-agent allow beta other          # start again from someone else's defaults (or: own)
droplet-agent pause beta                # and: droplet-agent resume beta
droplet-agent pause --all               # Pause everything (resume --all)
droplet-agent peers                     # shows each one's relation, what's off, and who's paused
```

This computer enforces its own switches, both ways, whatever the other
device does: a clipboard from someone else's laptop is refused with a
reason it can show ("t15 doesn't allow the clipboard from you"), and this
computer's clipboard never goes to it. The other device is told how it's
treated, so its app can grey out what won't work and say "Paused by t15".
Devices paired before this (and, with a hub, every device it lists) are your own,
with everything on, as before. The protocol: docs/mesh.md §9.9.

### An iPhone (experimental)

An iPhone has no droplet app; it uses droplet's web app
(`droplet.noxeratech.com/app`, added to the Home Screen), which connects
straight to this computer over WebRTC, with no server in between
([docs/iphone.md](../docs/iphone.md)). It's built in and on: there's
nothing to set up.

1. Open **Droplet** and click **Pair an iPhone** (or pick **Pair an iPhone…**
   in the tray or menu bar; in a terminal, `droplet-agent pair --qr`).
   It shows a QR code.
2. On the iPhone, open `droplet.noxeratech.com/app` in Safari and add it to
   the Home Screen (Share → Add to Home Screen). Open it from there, tap
   **Pair a computer**, and scan the code.
3. Accept on the computer if both show the same four digits.

The iPhone is then a peer like the others: `droplet-agent text iPhone …` and
`send-file` reach it while its app is open (and wait in the outbox until
then), and what it sends lands in `~/Downloads/droplet` and the chat.

**If it doesn't work.** `droplet-agent status` has an `iphone:` line, and
`droplet-agent doctor` checks it:

- *Not installed*: the installer adds the iPhone link's one extra package,
  aiortc (about 1 MB; the plain `pip install aiortc` would also pull in
  PyAV, about 100 MB of video codecs it never uses, so it's installed with
  `--no-deps`). If that failed, `droplet-agent doctor` offers to install it,
  or run:

  ```sh
  ~/.local/share/droplet-agent/bin/python -m pip install --no-deps 'aiortc>=1.9'
  ```

  then restart the agent.
- *The firewall*: the iPhone connects to UDP port 1739 (or the next free one
  up to 1749). Fedora's desktop firewall already allows it; elsewhere
  `droplet-agent doctor` gives the command, such as
  `sudo firewall-cmd --permanent --add-port=1739-1749/udp && sudo firewall-cmd --reload`
  or `sudo ufw allow 1739:1749/udp`. On a Mac, say **Allow** if macOS asks
  whether Python may accept incoming connections.
- To turn it off: `"iphone": {"enabled": false}` in `config.json` (see
  [Settings](#settings)).

## Droplet's window

**Droplet** in the app menu (or `droplet-agent app`) opens a window like the
Windows app's:

- **Devices**: each paired device as a card, with how it's reached now
  (*Connected on this network*, *Connected via Tailscale*, *On this network*,
  or *Not reachable*, when what you send waits for it) and **Send files…**,
  **Send clipboard**, **Ring** and **Message**, and **Pause** / **Resume**.
  Someone else's device has a **Someone else's** badge and a line saying
  what's off; a paused one says **Paused** (or *Paused by* it, when it
  paused this computer), and what can't be used is greyed out. **⋯** has
  Stop ringing, **Permissions…** (whose device it is, and a switch for each
  capability with a line on what it does), **Send a link…**,
  **Nickname…** (what you call it here, shown instead of its own name, which
  stays small beside it; never sent), About this device and Unpair.
  Drop files on a card to send them; the card says when they've arrived,
  failed, or wait in the outbox. Each file on its way to or from a device
  shows on its card as it goes: its name, a progress bar, *45% · 12 s left
  · 3.2 MB/s*, and **Cancel** (the other device is told, and what came of
  it is deleted there). **Select** picks several devices (or **All my
  devices**) and sends them all the same files, clipboard, message or link:
  each gets its own copy, and the status line says how it went for each
  (sent, waiting because it's paused or away, or refused).
- **Pair a device**: **Pair an iPhone** first (a QR code to scan with
  droplet's web app on the iPhone), then the droplet devices on this
  network, or one by its address. Both screens show the same four digits:
  **They match**, then **My device** or **Someone else's** (two big
  choices, each saying what it allows), then accept on the other device.
- A device **asking to pair** shows on top of every page, with its code and
  **Accept** (which asks: my device, or someone else's?) / **Decline**.
- **Messages**: a chat with each device, newest at the bottom. Enter sends
  (Shift+Enter for a new line); a message to a device that can't be reached
  waits and goes when it can. A link (or a message that's only a link) has
  an **Open** button. A link from your own device opens in your browser by
  itself; from someone else's, only when you press Open. Only `http` and
  `https` links ever open.
- **Received**: the latest files your devices sent, to open or show in the
  folder.
- **Settings**: this computer's name (**Rename…**: your devices see the
  new name at once), id and
  fingerprint; **Pause
  everything** (at once, no restart; a banner on every page says so, with
  **Resume everything**); clipboard sync, your phone's notifications and
  what your devices may control here (saved to `config.json`, and the agent
  restarts to use them); the tray; about.

Like the tray it's a separate process that does everything through the
running agent; when the agent isn't running it says so, with **Start it**.
Opening it again brings the open window to the front. It's Qt (PySide6),
installed as the agent's `app` extra; on a computer installed without it:

```sh
~/.local/share/droplet-agent/bin/python -m pip install 'droplet-agent[app]'
```

Without PySide6, Droplet in the app menu starts the tray and says where it is.

## The tray

`droplet-agent tray` puts droplet in the system tray. Its menu lists:

- **Open Droplet**: [the window](#droplets-window), when it's installed;
- **Pair an iPhone…**: the window, showing the code an iPhone scans (without
  the window, a notification says to run `droplet-agent pair --qr`);
- this computer's name, **Rename this computer…** (the window's Settings, or a
  desktop dialog without it), and **Pause everything** (or **Resume everything**);
- **Transfers**, while files are on their way: each with how far it has got
  and its speed and time left, and **Cancel**;
- **Send files to all my devices…**, when you have more than one;
- each trusted device with how it can be reached (*connected*, *nearby* on
  the LAN, *not reachable*, or *paused*; *(someone else's)* after the name
  of one). Each has **Send files…** (the desktop's file picker; a
  notification says when they've arrived, failed, or are waiting in the
  outbox), **Send clipboard**, **Send link from clipboard** (when the
  clipboard holds a web link when the menu opens), **Ring**, and **Pause** /
  **Resume**; what that device can't have right now is greyed out. A device
  with a nickname is listed by it;
- each device **asking to pair**, with its code, and **Accept: it's my
  device**, **Accept: it's someone else's** / **Decline**. While one is
  waiting the icon gets an orange dot and asks for attention;
- **Open received files**.

The tooltip says how many devices are connected. While everything is
paused the icon is greyed with an orange pause sign, and the tooltip
starts "Everything is paused". When the agent isn't running the icon greys
out and the menu says so; it picks up again when the agent starts.

It speaks the StatusNotifierItem protocol, so it shows on Plasma, most
Wayland bars (waybar, and others with a tray), and on GNOME with the
AppIndicator extension (Ubuntu has it already). It's a small separate
process that talks to the agent the way the CLI does; the systemd service
can't show icons, so the tray starts with your desktop session instead:
the installer adds `~/.config/autostart/io.github.ferinmtk.DropletAgent.Tray.desktop`
and starts it (`--no-tray` leaves it out). On a computer installed before
the tray existed:

```sh
droplet-agent tray --autostart      # start it now, and with the desktop from now on
droplet-agent tray --no-autostart   # stop that, and close it
```

Starting it again replaces the one running, so there's only ever one.

## On a Mac

Free, and no Apple developer account or App Store needed. Open **Terminal**
(in Applications → Utilities) and paste:

```sh
curl -fsSL https://github.com/Ferinmtk/droplet/releases/latest/download/install-agent.sh | sh
```

It needs Python 3 (3.9 or newer). On a Mac without it, macOS offers to
install Apple's Command Line Tools, which bring it (or run
`xcode-select --install`, a few minutes); Python from
[python.org](https://www.python.org/downloads/macos/) works too. Then run the
command again. It uses python.org's Python if there is one, then Apple's, then
any other (Homebrew's): the first two keep the permissions you give the agent
across their updates, while after a Homebrew Python upgrade macOS asks again
(and the installer should be run again).

What it sets up, all in your own user account (no admin password):

- the agent, in `~/.local/share/droplet-agent`, and `droplet-agent` in
  `~/.local/bin` (added to your PATH in `~/.zprofile` for new Terminal windows);
- a **LaunchAgent**, `~/Library/LaunchAgents/io.github.ferinmtk.DropletAgent.plist`,
  which starts the agent now and every time you log in, and restarts it if
  it stops (`--no-service` leaves it unloaded). Its log is
  `~/Library/Logs/droplet-agent.log`;
- droplet in the **menu bar**, with the same menu as the Linux tray (your
  devices, Send files…, Send clipboard, Ring, pairing requests with Accept
  and Decline, Open received files), started now and at login by a second
  LaunchAgent (`…DropletAgent.Menu.plist`). It has a **Quit** item; it comes
  back at the next login, or with `droplet-agent tray --autostart`;
- **Droplet** in Launchpad and Spotlight: `~/Applications/Droplet.app`, a
  small app the installer writes on your Mac (so macOS doesn't quarantine
  it), which opens [Droplet's window](#droplets-window).

The menu bar icon and the window are Qt (PySide6, about 80 MB from PyPI),
installed by default on a Mac (`--no-app` leaves them out, and Droplet.app
with them; `--no-tray` leaves out the menu bar and Droplet.app). If PySide6
can't be installed (a Python too old for it), the agent and the commands
still work.

**Allow what you want your devices to do.** macOS asks for some things once,
under **System Settings → Privacy & Security**. The agent runs on Python, so
that's the name listed there:

- **Accessibility**: remote control (mouse, keyboard, typing) and the media
  keys. The first time the agent runs, macOS asks and lists Python there;
  switch it on, and remote control starts working a few seconds later. If
  Python isn't listed, add it with **+**.
- **Screen Recording** (or Screen & System Audio Recording): screenshots.
  Without it, a screenshot shows the desktop picture but no windows.
- If the firewall is on and macOS asks whether Python may **accept incoming
  network connections**, say **Allow**: that's how your phone reaches the Mac.

`droplet-agent doctor` says which of these are still missing.

What works on a Mac:

| | how |
|---|---|
| **pairing, chat, files, ring, clipboard** | the same as on Linux (the mesh). Files land in `~/Downloads/droplet`; a ring plays the Glass sound; notifications appear in Notification Centre |
| **input** | Quartz events (after Accessibility is allowed); text is typed as Unicode, so any character works |
| **media** | volume and mute, and play/pause, next and previous through the media keys. macOS doesn't let other apps read what's playing, so there's no title or artwork |
| **lock** | locks the screen, like the menu bar's Lock Screen |
| **screenshot** | `screencapture` (after Screen Recording is allowed) |
| **clipboard** | text, checked once a second; text a password manager marks as concealed is never sent |
| **battery** | from `pmset` |

Commands are the same as on Linux. `droplet-agent status` shows the
LaunchAgent's state; to restart the agent:
`launchctl kickstart -k gui/$(id -u)/io.github.ferinmtk.DropletAgent`.

**Uninstall:** `droplet-agent uninstall` stops the agent and the menu bar
icon and removes both LaunchAgents, Droplet.app, the agent and its settings.
Then switch Python off under Privacy & Security if you like.

## Commands

| command | what it does |
|---|---|
| `droplet-agent status` | what works here and why the rest doesn't (with a hub: also the hub, its pinned fingerprint and the route in use). Changes nothing, shows no dialogs |
| `droplet-agent doctor` | how to fix what's missing, with the exact commands |
| `droplet-agent run` | run in the foreground (the service does this). `--dry-run` only logs what it would do; `-v` for more detail |
| `droplet-agent peers` | the devices this one talks to directly, who's nearby, who's asking to pair, and what's waiting to be sent |
| `droplet-agent pair [PEER]` | pair directly with a device; with nothing, answer the devices asking (`--accept`, `--deny`); `--qr` pairs an iPhone (see [an iPhone](#an-iphone-experimental)). Asks whether it's your device or someone else's (`--own`, `--other`) |
| `droplet-agent unpair PEER` | stop trusting a directly paired device |
| `droplet-agent allow PEER CAPABILITY on\|off` | switch what a device may do (`files`, `chat`, `clipboard`, `notify`, `control`, `ring`, `access`); `allow PEER own\|other` starts again from those defaults. See [your devices and someone else's](#your-devices-and-someone-elses) |
| `droplet-agent pause PEER`, `resume PEER` | stop sharing anything with a device until resumed; `--all` for everything |
| `droplet-agent text`, `send-file`, `ring`, `clip`, `send` | send to a device: see [the mesh](#the-mesh-talking-to-your-devices-directly). `text`, `send-file` and `clip` take several devices: `pixel,t15`, `--to pixel --to t15`, or `--all` (all your own devices that take it); each gets its own result. `send-file` shows how far it has got in a terminal |
| `droplet-agent open-link PEER URL` | open a web link on another device: it opens in the browser of your own device, and waits with an Open button on someone else's. Only `http` and `https` |
| `droplet-agent transfers`, `cancel ID` | files being sent and received, with how far each has got; cancel one (the other device is told, and what came of it is deleted) |
| `droplet-agent rename NAME` | give this computer a new name: your devices see it at once |
| `droplet-agent nickname PEER [NICKNAME]` | call a device something else on this computer only (never sent); with no nickname, back to its own name |
| `droplet-agent app` | open [Droplet's window](#droplets-window) (`--page` opens it on a page: `devices`, `pair`, `messages`, `received`, `settings`, or `rename`, which asks for this computer's new name), or bring it to the front |
| `droplet-agent open` | what Droplet in the app menu runs: starts the tray if it isn't running, and opens the window (without PySide6, says where the tray is). `--install` only adds Droplet to the app menu |
| `droplet-agent tray` | droplet in the system tray: see [the tray](#the-tray). `--autostart` / `--no-autostart` |
| `droplet-agent uninstall` | stop the service and the tray. Remove the agent, its settings, the service file, the tray's autostart entry and Send with Droplet in the file managers |

Logs: `journalctl --user -u droplet-agent -f` (on a Mac: `~/Library/Logs/droplet-agent.log`).

## What it can do, and how

The agent only offers what works on this computer right now, and only what the
config allows.

| capability | how |
|---|---|
| **input** | The first that works: the desktop's **RemoteDesktop portal** (Plasma, GNOME), then **uinput** (any compositor, e.g. niri, sway, Hyprland), then **xdotool** on X11 |
| **media** | `playerctl` for players (MPRIS), `wpctl` for the default output's volume and mute |
| **lock** | `loginctl lock-session` on desktops with their own lock screen (Plasma, GNOME…), otherwise `gtklock`, `swaylock`, `hyprlock` or `waylock` |
| **screenshot** | The portal's Screenshot, then the desktop's own tool (`spectacle`, `gnome-screenshot`, `niri msg action screenshot-screen`, `grim`), then `import` on X11. Sent to the device that asked |
| **clipboard** | `wl-paste --watch` / `wl-copy` on Wayland, `xclip` or `xsel` on X11. Text only, at most 256 KB, at most one change a second |

It also publishes the battery level when the computer has one.

### Input through the portal (Plasma, GNOME)

The first time the agent starts, the desktop asks you to **allow remote
control**. Say yes. The agent asks for a permanent grant and keeps the restore
token the desktop gives back, so later starts don't ask again. While it's
allowed, Plasma shows a remote-control icon in the system tray; ending the
session there switches input off until the agent restarts. If you said no,
`systemctl --user restart droplet-agent` asks again.

Text is typed as keysyms, independent of the keyboard layout.

### Input through uinput (niri, sway, other compositors)

`/dev/uinput` belongs to root, so it needs a one-time root step. The agent
prints the exact commands for your user with `droplet-agent doctor`; for a
user whose group is `alice` they are:

```sh
echo 'KERNEL=="uinput", SUBSYSTEM=="misc", GROUP="alice", MODE="0660", OPTIONS+="static_node=uinput"' | sudo tee /etc/udev/rules.d/60-droplet-uinput.rules
echo uinput | sudo tee /etc/modules-load.d/droplet-uinput.conf
sudo modprobe uinput
sudo udevadm control --reload-rules
sudo udevadm trigger --action=add --sysname-match=uinput
systemctl --user restart droplet-agent
```

This gives only your own user's group write access to `/dev/uinput`, so
nothing else on the system can create virtual input devices.

uinput sends key positions, not characters, so text is typed as on a US
keyboard. Characters a US keyboard can't type are handed to `wtype` when it's
installed (it types any Unicode on wlroots compositors and niri); without it,
accents are dropped (é → e) and the rest is skipped. On Plasma and GNOME the
portal types everything. The compositor also applies its own pointer
acceleration to the virtual mouse.

## Settings

`~/.config/droplet-agent/config.json`:

```json
{
  "hub": "https://t15.example.ts.net",
  "token": "…",
  "device": {"id": "…", "name": "slim"},
  "hub_identity": {
    "id": "9b16173d305cd15a", "name": "t15",
    "fingerprint": "3c10…2094",
    "lan": ["192.168.100.20"], "https_port": 8443, "http_port": 8000,
    "tailnet": "https://t15.example.ts.net"
  },
  "pending": false,
  "caps": {"input": true, "media": true, "lock": true, "screenshot": true, "clipboard": true},
  "input_backend": "auto",
  "uinput_text": "auto",
  "lock_command": null,
  "screenshot_command": null,
  "clipboard_max_bytes": 262144,
  "mesh": {"enabled": true, "port": null, "downloads": null, "max_rate": 0, "announce": true,
           "phone_notifications": true},
  "file_manager_menus": true,
  "iphone": {"enabled": true, "port": null, "app_url": "https://droplet.noxeratech.com/app/"}
}
```

- **hub_identity**: who the hub is, written by setup and kept current by
  the agent (`lan` is the last addresses that worked). Leave it alone; to
  trust a new certificate, run `droplet-agent setup`.
- **pending**: `true` while this computer waits to be let in.
- **caps**: set any to `false` and the agent neither offers it nor acts on it.
- **input_backend**: `auto`, `portal`, `uinput`, `x11`, `quartz` (a Mac's), or `log` (does nothing).
- **uinput_text**: `auto` (use wtype when installed) or `ascii`.
- **lock_command**: e.g. `["swaylock", "-f"]`. `null` picks one.
- **screenshot_command**: e.g. `["grim", "{out}"]`, where `{out}` is the PNG
  path to write. `null` picks one.
- **mesh**: `enabled: false` turns direct connections off (the agent then
  only talks to the hub). `port`: a fixed mesh port (`null`: 1739, or the
  next free one up to 1749). `downloads`: where files sent directly land
  (`null`: `~/Downloads/droplet`, following your desktop's download folder).
  `max_rate`: bytes a second when sending files directly (0: no limit).
  `announce: false` stops announcing over mDNS (peers then need its address).
  `phone_notifications: false` stops showing a paired phone's notifications
  here, and tells the phone not to send them (the `notify` cap goes).
- **file_manager_menus**: `false` takes **Send with Droplet** out of the file
  managers' right-click menus (Linux). The agent removes its files within a minute.
- **iphone**: [the iPhone link](#an-iphone-experimental). `enabled: false`
  turns it off (and takes **Pair an iPhone** out of the tray). `port`: its UDP
  port (`null`: the mesh's port number). `app_url`: the web app its QR code opens.

Restart the service after editing: `systemctl --user restart droplet-agent` (on a Mac:
`launchctl kickstart -k gui/$(id -u)/io.github.ferinmtk.DropletAgent`).

## Security

Anyone who can open droplet can control a computer whose agent offers input:
a device you've paired with. Switch off what you don't want under `caps`.

On the mesh, a device is trusted only by its certificate's fingerprint: a
direct pairing you confirmed by comparing codes (or, with a hub, its
roster). Every
connection is mutual TLS. A device whose certificate isn't trusted is
refused in the TLS handshake; one with no certificate can only ask to
pair. Pairing commits both sides to random numbers before the code exists,
and the asking device signs with its key, so an attacker in the middle
can't make the two codes match, and nobody can pair with someone else's
certificate. Files offered to one device can only be fetched by that
device. The agent's local commands reach it over a socket only your user
can open. The agent never runs anything a message
supplies: commands are a fixed list, media players must be ones `playerctl`
lists, and numbers are clamped. Clipboard text that a password manager marks as
secret (KeePassXC does) is never sent.

## Optional: a hub

Most people don't need this: everything above works without it. A droplet
**hub** is a home server for advanced setups: a web app, a mailbox for
devices that are off, and remote access over Tailscale. With one, the agent
also keeps a WebSocket open to it, and falls back to it when the other
device can't be reached directly ("through the hub", or "to the hub's
mailbox" when it's off). Droplet's window shows the hub in Settings only on
a computer linked to one.

**Who it trusts, with a hub:** every device on your hub, automatically. The
hub sends the agent its **roster**: the certificates of all the devices
you've let in. The agent keeps a copy, so they keep reaching each other when
the hub is down, and over Tailscale when you're away. Remove a device on the
hub and every agent stops trusting it. Renaming this computer renames it on
the hub too, under the hub's rules.

**Security, with a hub:** the agent only sends its token to the hub it paired
with: over the LAN, to the pinned certificate; over the tailnet, with
verified TLS; on the hub machine, over loopback. The roster lists only
devices you've let in, and carries no tokens.

| command | what it does |
|---|---|
| `droplet-agent setup` | find the hub on this network and join it (lists the hubs it finds; asks when there's more than one). On a linked computer: read the hub's identity again |
| `droplet-agent setup --hub URL --code 123456` | link to a given hub (`http://<address>:8000`, or its tailnet URL). `--name NAME` joins as a new device, `--pin` uses the hub's PIN instead of waiting to be allowed |

### Linking to a hub

A [hub](../README.md) adds a web app, a mailbox for devices that are off,
and remote access over Tailscale. If you run one, it serves the installer
and the agent itself, and links the computer to it. On the computer you
want to control, open droplet in its browser, go to **Devices → Link an
app**, and run the command it shows, with the hub's address in it. On the
home Wi-Fi that's its LAN address, and no Tailscale is needed:

```sh
curl -fsSL http://<hub's LAN address>:8000/agent/install.sh | sh -s -- --code 123456
```

or, from anywhere on your tailnet:

```sh
curl -fsSL https://<hub's tailnet name>/agent/install.sh | sh -s -- --code 123456
```

That installs the agent the hub serves (the same version as the hub), and
links to the hub: the token and the hub's identity go in
`~/.config/droplet-agent/config.json` (mode 600). The release's installer
does the same with `--hub URL`. An agent installed without a hub links to
one later with `droplet-agent setup`.

**Without a link code** (a computer with no browser, like the hub), leave
`--code` out. The computer joins as a new device named after itself (or
`--name NAME`). Over the tailnet it's in straight away. Over the LAN it
waits: it prints a four-digit code, and one of your devices gets "slim wants
to join, code 1234: Allow / Deny". Check the codes match and allow it. Or
give the hub's PIN with `--pin 1234`, if it has one.

### How it finds the hub

The agent talks to the hub directly on the home network,
and uses Tailscale only when it isn't there ([docs/local-first.md](../docs/local-first.md)).
Each time it connects it tries, in order:

1. **hub-local**: on the hub machine itself, `http://127.0.0.1:<port>`. The
   fastest, and no Tailscale at all.
2. **LAN**: the hub's LAN HTTPS, `https://<address>:8443`. It finds the
   address over mDNS (`_droplet._tcp`), or uses the one that worked last:
   the hub's IP changes with DHCP, so an address is only a hint.
3. **tailnet**: the hub's tailnet URL, with ordinary TLS.

While on the tailnet it keeps looking for the LAN (every few minutes, and at
once when this computer's network changes) and moves back when it's there.
`droplet-agent status` shows the route in use.

**The LAN certificate is pinned.** The hub's LAN certificate is
self-signed, so the agent trusts it by its SHA-256 fingerprint, stored when
it paired: read over the tailnet (verified TLS) when it has that, or on
first contact over the LAN, confirmed by you allowing the device with the
matching code. The check runs right after the TLS handshake, before the
agent sends anything, so a machine that isn't your hub never sees the token.
If the certificate ever differs, the agent refuses that address and says:

```
the hub's identity changed: … Either that isn't your hub, or its certificate
was regenerated. Nothing was sent to it. If you trust it, re-pair with: droplet-agent setup
```

It never switches silently. `droplet-agent setup` (with nothing else) reads
the hub's identity again over a route that proves who it is (the tailnet,
or loopback on the hub machine) and keeps the link. Without Tailscale, pair
again: `droplet-agent setup --name NAME` or `--code`.

An agent set up before this (its config holds only a hub URL) reads the
hub's identity from that URL the first time it runs, and stores it.

## Development

```sh
cd agent
python -m venv .venv && .venv/bin/pip install websockets jeepney zeroconf pytest simple-websocket cryptography
.venv/bin/python -m pytest tests                 # unit tests
.venv/bin/python tests/e2e_local.py http://127.0.0.1:8822   # against a local hub
.venv/bin/python tests/e2e_lan.py 8851           # routes, against a hub on the LAN
.venv/bin/python tests/e2e_mesh.py direct        # two agents with no hub, and an untrusted third
.venv/bin/python tests/e2e_mesh.py hub http://127.0.0.1:8861 <hub pid>   # the roster, hub down, mailbox, outbox
.venv/bin/pip install 'PySide6-Essentials>=6.6'  # then the window's tests run too (offscreen)
.venv/bin/python -m droplet_agent app --demo     # the window, with pretend devices and no agent
.venv/bin/python tests/tls_probe.py              # the mesh's mutual TLS on this Python's OpenSSL/LibreSSL
```

The same tests run on a Mac (CI's `macos-latest` job runs them, the
two-agent e2e, and the installer with launchd, on both Apple's Python and a
python.org one). The Mac's code is `macos.py` (launchd, Droplet.app, the
system tools, the framework calls through ctypes), `macmenu.py` (the menu
bar) and `inject/quartz.py` (input); elsewhere it's a `sys.platform ==
"darwin"` branch beside the Linux code.

`tests/e2e_local.py` links an agent to a throwaway hub with a real link code,
runs it with the dry-run backends and drives it from a fake controller.
`tests/e2e_lan.py` needs a throwaway hub listening on the LAN
(`DROPLET_HOST=0.0.0.0`): it finds it over mDNS, checks the hub-local route,
and moves a dry-run agent from the pinned LAN to a stand-in tailnet and back.
`tests/e2e_mesh.py` runs separate dry-run agent processes, each with its
own HOME, and drives them with the real commands: pairing, a 50 MB file
interrupted and resumed, input, ring, clip, an untrusted third agent,
unpairing; with a throwaway hub, the roster, the hub stopped and
restarted, the mailbox and the outbox.

The mesh lives in `droplet_agent/mesh/` and reaches the rest of the agent
only through `mesh_host.py`. The window lives in `droplet_agent/app/`: what
it shows is worked out in `model.py`, without Qt, and every request to the
agent runs on a worker thread (`agent.py`), never on the window's.

The hub serves the agent at `/agent/install.sh`, `/agent/droplet-agent.tar.gz`
and `/agent/droplet_agent-<version>-py3-none-any.whl`, built from this
directory (`agent_dist.py`). `droplet_agent/mediactl.py` is a link to the
hub's `mediactl.py`, so the hub's media card and the agent read players and
volume the same way.
