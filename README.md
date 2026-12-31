# WireGuard VPN

WireGuard VPN status and control in the [Omarchy](https://omarchy.org/) bar. A compact icon-only widget — green shield-check while a tunnel is up, dimmed shield-off when disconnected — and clicking it opens a picker for every `wg-quick` config in `~/vpn` with Connect / Disconnect buttons.

![WireGuard VPN preview](preview.png)

## Install

```bash
omarchy plugin add https://github.com/jhonoryza/omarchy-vpn --enable
```

Pick the `centerBegin` section when prompted (the default). The widget stays clear of the packed right side of the bar there; any section works, e.g. `omarchy plugin enable vm.vpn right`.

The plugin id is `vm.vpn`.

## Requirements

- Omarchy 4.x with Quickshell and the built-in `omarchy.polkit` agent
- WireGuard tools: `wg-quick` and `wg` (`wireguard-tools`), plus `jq` and `pkexec`
- One `<interface>.conf` per tunnel in `~/vpn` (or a `configDir` you set). The file name becomes the `wg-quick` interface name, so it must be 1–15 characters from `[A-Za-z0-9_=+.-]`.

## Usage

- **Bar**: a 27 px icon slot like the other compact icon widgets — a green shield-check while a WireGuard interface from the config folder is up, a dimmed shield-off otherwise. Hovering shows a tooltip with the state and interface name (`WireGuard VPN: Connected · office — click to manage`) or the number of available configs when disconnected. The widget polls `wg show interfaces` and the config folder every 2 s, so tunnels brought up or down in a terminal show up on their own. Right-click refreshes immediately.
- **Panel** (left-click the widget): lists every `*.conf` in the config folder with its state — green dot + `Connected`, or grey dot + `Disconnected`. The active row has a `Disconnect` button; inactive rows have `Connect`.
- **Switching**: clicking `Connect` on another row while a tunnel is up brings the current interface down and the new one up in a single authorization prompt. The row caption warns `Disconnected · replaces <active>` before you click.
- **Errors** (cancelled auth, missing config, invalid name, `wg-quick` failures) appear in a red box at the top of the panel; a successful action shows a green confirmation.
- **Keyboard**: arrows or `j`/`k` move the row cursor, `Enter`/`Space` runs the row action, `r` refreshes, `Esc` closes the panel.
- **IPC** (from a terminal or script):

  ```bash
  omarchy-shell vm.vpn status          # JSON: connected, interfaces, configDir, configs, busy, error, notice
  omarchy-shell vm.vpn open            # open the panel (close/show/hide/toggle also work)
  omarchy-shell vm.vpn up <name>       # start <name> (or switch to it), prompts for auth
  omarchy-shell vm.vpn down <name>     # stop <name>, prompts for auth
  ```

## Settings

Per-widget entry in `~/.config/omarchy/shell.json`:

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `configDir` | string | `~/vpn` | Folder holding `wg-quick` `*.conf` files |
| `refreshSeconds` | integer 1–10 | 2 | Poll interval for `wg show interfaces` and the config folder |

## How authentication works

The shell runs as your user, so `wg-quick up/down` cannot run directly. The widget calls

```bash
pkexec ~/.config/omarchy/plugins/vm.vpn/bin/vpn-ctl up|down|switch <configDir> <name> [old…]
```

and the Omarchy polkit agent shows its password dialog. The dialog heading is customised through `omarchy-shell omarchy.polkit expect …` (`Connect VPN · work`, `Disconnect VPN · office`, `Switch VPN to home`); the exact command line is shown underneath.

- No sudoers drop-in or custom polkit rule is needed: the stock `org.freedesktop.policykit.exec` action with admin auth applies.
- Cancelling the dialog (Esc) exits `pkexec` with 126 and the panel reports `Authentication cancelled — nothing was changed.`
- A refused/failed authorization (127) is reported as an authorization error; `wg-quick`'s own stderr (for example a broken config) is shown in the error box.
- `switch` runs `wg-quick down` on each active interface and then `wg-quick up` on the target inside one `vpn-ctl` invocation, so one password prompt covers the swap. If the down step fails the target is not started; if the up step fails the panel reports that the previous VPN was disconnected and the new one failed.

## Files

| File | Purpose |
|------|---------|
| `manifest.json` | Plugin manifest (id `vm.vpn`, kind `bar-widget`, entry `Panel.qml`, defaults + settings schema). |
| `Panel.qml` | Bar button + popup panel, state polling, action sequencing, error/notice UI, IPC. |
| `bin/vpn-status` | Unprivileged probe: prints one JSON line with active interfaces and `~/vpn/*.conf` states. Reads file names only. |
| `bin/vpn-ctl` | Privileged helper run through `pkexec`: `up`, `down`, `switch`. Validates names and paths, then calls `/usr/bin/wg-quick`. |

## Manual install

If you prefer not to use `omarchy plugin add`:

```bash
git clone https://github.com/jhonoryza/omarchy-vpn ~/.config/omarchy/plugins/vm.vpn
omarchy plugin validate ~/.config/omarchy/plugins/vm.vpn
omarchy-shell shell rescanPlugins
omarchy plugin enable vm.vpn centerBegin --index 0
```

After editing `Panel.qml` by hand, restart the shell (`omarchy-restart-shell`); the plugin watcher's hot reload did not reliably recompile an already-loaded widget.

## Update

```bash
omarchy plugin update vm.vpn
```

For a manual clone, `git -C ~/.config/omarchy/plugins/vm.vpn pull` and restart the shell.

## Remove

```bash
omarchy plugin remove vm.vpn
```

Or manually:

1. Delete the plugin folder: `rm -rf ~/.config/omarchy/plugins/vm.vpn`
2. Remove the `"id": "vm.vpn"` entry from the bar layout in `~/.config/omarchy/shell.json`.
3. Restart the shell: `omarchy restart shell`

## Notes

- Interface names come from the config file basename; `wg-quick` requires 1–15 characters from `[A-Za-z0-9_=+.-]`. Configs with other names are listed with a red `Invalid name (max 15 chars)` caption and their Connect button is disabled.
- `bin/vpn-status` and `bin/vpn-ctl` never read or print config contents — only file names, interface names, and `wg-quick`'s own error output.
- Out of scope: non-`wg-quick` VPNs, kill switch/firewall rules, editing configs, auto-connect on boot.

## License

[MIT](LICENSE)
