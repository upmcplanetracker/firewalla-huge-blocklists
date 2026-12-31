# Firewalla Unbound: Advanced Blocklist Integration (External Lists)

A script that downloads massive third-party blocklists (OISD Big, HaGeZi Pro/Ultimate/TIF, StevenBlack and more), converts them to Unbound's format, and loads them into Unbound on your Firewalla. Use it when you want "Big" or "Ultimate" protection beyond the target lists the Firewalla app provides.

> Thanks to the maintainers of the blocklists this builds on ([OISD](https://oisd.nl/), [HaGeZi](https://github.com/hagezi/dns-blocklists), [StevenBlack](https://github.com/StevenBlack/hosts)) and to [NLnet Labs](https://nlnetlabs.nl/projects/unbound/about/) for Unbound.

> [!WARNING]
> **AI-assisted code.** Claude (Opus 5.5) was used to improve the original script and its documentation. The script runs as root on your router, so read it before you run it. It tests every update and rolls back automatically, and the [rescue steps](docs/CONFIGURATION.md#rescue-your-firewalla) are there if something goes wrong.

> [!IMPORTANT]
> Not affiliated with or endorsed by Firewalla, OISD or any other organization. Use at your own risk, and **never run `sudo apt upgrade`** on a Firewalla.
>
> - These lists **won't appear** in the app's "Blocked Flows" or stats, and can't be toggled in the app. Everything is managed over SSH (or, optionally, from blocktop's Lists screen). To see what they block, and **which list blocked it**, use [firewalla-unbound-blocktop](https://github.com/upmcplanetracker/firewalla-unbound-blocktop) (see [below](#see-what-your-lists-block)).
> - **DNS Booster must stay ON**, and **Unbound must be your resolver**. Set up the [DoT config](https://github.com/upmcplanetracker/firewalla-unbound-DoT-config) first for the cache size.
> - Big lists need RAM. Gold Plus/Pro can run 400k+ domains, Gold/Orange/Purple about 100k, Purple SE should stick to light lists. See [Hardware tiers](docs/CONFIGURATION.md#4-hardware-tiers--memory).

## Quick start

SSH into the Firewalla:

```bash
cd /home/pi
curl -fO https://raw.githubusercontent.com/upmcplanetracker/firewalla-huge-blocklists/main/update_dns.sh
chmod +x update_dns.sh

sudo ./update_dns.sh                                   # creates the blocklists.env template
sudo nano /home/pi/.firewalla/config/blocklists.env    # remove the # in front of the lists you want
sudo ./update_dns.sh                                   # download, convert, test, install
sudo ./update_dns.sh --install-cron                    # daily updates (survives reboots)
sudo ./update_dns.sh --status                          # check it worked
```

The `.env` format is `LIST_NAME|URL|OUTPUT_FILE`, one list per line. Your `blocklists.env` is never overwritten, and a typo in it never deletes a list. Every update is tested with a temporary Unbound first, a failed list keeps its previous version, and everything is rolled back if Unbound doesn't come back healthy. A run that gets killed half-way is cleaned up and finished by the next one.

## See what your lists block

[firewalla-unbound-blocktop](https://github.com/upmcplanetracker/firewalla-unbound-blocktop) is a dashboard (terminal or browser) that runs on another Linux host. It shows the top blocked domains, a live view, and **blocks per list** from the files this script writes. By default it only reads them, needs no setup for them, and picks up list changes on its own. Optionally (blocktop v2.0.0+, `LIST_MANAGE=on`, off by default) you can also add, edit, enable, reorder and update lists from its Lists screen with live progress, preview an update before applying it, set the schedule and allow a blocked domain; it does that by running this script, which stays fully usable on its own. One blocktop (v2.8.0+) can show [several Firewallas](docs/CONFIGURATION.md#several-firewallas); this script runs on each of them. How the two fit together: [Working with blocktop](docs/CONFIGURATION.md#working-with-firewalla-unbound-blocktop).

## For other tools

`--status --json`, `--list-env`, `--validate`, `--check-url`, `--only`, `--progress` and `--install-cron` / `--remove-cron` give other tools JSON and step-by-step progress to drive the script. blocktop v2.0.0+ uses them for its list management (needs script v3.2.0 or newer; any later version works). Optional; the script works the same without them. See [Machine-readable interface](docs/CONFIGURATION.md#machine-readable-interface).

## Documentation

Everything else is in **[docs/CONFIGURATION.md](docs/CONFIGURATION.md)**:

- [Supported list formats](docs/CONFIGURATION.md#3-supported-formats-auto-detected--converted) and [hardware tiers](docs/CONFIGURATION.md#4-hardware-tiers--memory)
- [Step-by-step install](docs/CONFIGURATION.md#installation--configuration) and [scheduling](docs/CONFIGURATION.md#step-7-schedule-automatic-updates)
- [Script features and options](docs/CONFIGURATION.md#script-features) and the [machine-readable interface](docs/CONFIGURATION.md#machine-readable-interface)
- [Testing](docs/CONFIGURATION.md#testing--verification), [troubleshooting](docs/CONFIGURATION.md#troubleshooting), [monitoring](docs/CONFIGURATION.md#monitoring) and [working with blocktop](docs/CONFIGURATION.md#working-with-firewalla-unbound-blocktop)
- [Rescue your Firewalla](docs/CONFIGURATION.md#rescue-your-firewalla)
- [Adding lists, popular URLs and whitelisting](docs/CONFIGURATION.md#customization)
- [Alerts when the nightly update fails](docs/CONFIGURATION.md#alerts-for-the-scheduled-run)
- [Updating](docs/CONFIGURATION.md#updating-the-script) and [uninstalling](docs/CONFIGURATION.md#uninstall) the script, and [contributing](docs/CONFIGURATION.md#contributing)

## Related Firewalla repos

- [firewalla-unbound-blocktop: dashboard of what Unbound blocks, per list](https://github.com/upmcplanetracker/firewalla-unbound-blocktop)
- [Configuring Unbound on Firewalla to use DNS-over-TLS](https://github.com/upmcplanetracker/firewalla-unbound-DoT-config)
- [Replacing FW Timekeeper with NTS via ntpd-rs](https://github.com/upmcplanetracker/ntpd-rs-nts-for-firewalla) and its [dashboard](https://github.com/upmcplanetracker/firewalla-nts-top)
- [Modern-only SSH crypto on Firewalla](https://github.com/upmcplanetracker/firewalla-ssh-hardening)

## Hobby project

I'm a hobbyist. This isn't meant for sale, and I never intend to make money from this repository. No thanks needed: I'm not doing this for attention.
