# Firewalla huge blocklists: configuration and reference

Everything beyond the quick start. [Back to the README](../README.md).

## Files in this Repository

*   **`update_dns.sh`** – The main script that downloads, validates, and updates your blocklists. Auto-detects and converts multiple formats.
*   **`blocklists.env`** – Your personal configuration file to define which lists to use. **This file is never overwritten by the script after creation.**
*   **`tests/run_tests.sh`** – Test suite (unit tests, tests of the [machine-readable interface](#machine-readable-interface) and end-to-end tests against a real Unbound). Not needed on the Firewalla.

> **Upgrading from v2?** Two things changed that you have to do by hand, because the script never touches your `.env` or crontab on its own:
> 1. **Fix your list URLs.** HaGeZi does not publish an `unbound/` format, so `.../unbound/pro.txt` and `.../unbound/ultimate.txt` have always returned 404, and the jsDelivr TIF URL fails once the file passes jsDelivr's 20 MB limit. Use the `wildcard/...-onlydomains.txt` URLs from the new [`blocklists.env`](../blocklists.env).
> 2. **Re-create the schedule** with `sudo /home/pi/update_dns.sh --install-cron`. Entries made with `sudo crontab -e` (as the old README said) are **wiped by Firewalla on every reboot/update**, which is the most likely reason your lists stopped updating. Run `sudo /home/pi/update_dns.sh --status` to see when each list was last updated.

* * *

## Critical: Before You Begin

### 1\. External List Management

*   **Scope:** This guide is strictly for non-Firewalla provided lists (e.g., OISD Big, HaGeZi Ultimate or Pro++).
*   **App Stats:** Blocks from these external lists **will not** appear in your MSP/app "Blocked Flows" or stats. I do have CLI commands below that will show you live, past 1 hour, and past 7 day blocked sites.
*   **App Toggles:** You cannot enable or disable these lists via the Firewalla interface. All management must be done via SSH.
*   **DNS Booster:** You must keep the **DNS Booster ON** in the Firewalla app since it is required to intercept your traffic and hand it to Unbound.
*   **Unbound:** You must be using Unbound as the DNS resolver. Please visit my [Firewalla Unbound DoT Configuration repo](https://github.com/upmcplanetracker/firewalla-unbound-DoT-config) first to learn how to set the Unbound cache size.
*   **VLANs:** No extra setup. Each network's dnsmasq (main LAN and every VLAN) forwards to the same Unbound, and the answer goes back to the client on the network it asked from, so the lists apply to every network that uses Unbound. Check in the app that Unbound is turned on for each VLAN you want covered: a network that isn't using Unbound skips these lists. The lists are the same for every network. Per-VLAN lists aren't possible, because Unbound sees every query as coming from dnsmasq (`127.0.0.1`).
*   **Works with the DoT config:** Both live in `unbound_local/`. Firewalla includes every file in that directory in alphabetical order and a file is parsed as a continuation of the one before it, so every file this script generates starts with its own `server:` line. It loads wherever it sorts, also right after the DoT config's `forward-zone:` block. Blocks use `always_null`, which is what the DoT repo's `log-local-actions` monitoring commands look for. The script never edits your DoT settings.

### 2\. Format & Compatibility

*   Unbound needs `local-zone:` entries. The script **converts every supported format** (see below), so you can use the provider's smallest/most convenient format.
*   Every entry is validated before it is written: anything that could stop Unbound from starting (quotes, spaces, empty labels, IP addresses, RPZ `@`/`NS` records) and reserved names (`localhost`, `local`, `broadcasthost`, `*.arpa`, …) are dropped.
*   **IP-only lists are not supported** – Unbound requires domain names to block. A list with fewer than 100 valid domains is rejected.

### 3\. Supported Formats (Auto-Detected & Converted)

The script can automatically detect and convert the following formats to Unbound's `local-zone` format:

| Format | Example | Notes |
|----------|----------|----------|
| Unbound Native | `local-zone: "example.com." always_null` | Already correct |
| RPZ | `example.com. CNAME .` | Converts to `local-zone` |
| Wildcard | `*.example.com` | Blocks entire domain and all subdomains |
| Hosts File | `0.0.0.0 example.com` or `127.0.0.1 example.com` | Extracts domain names |
| Adblock | <code>&#124;&#124;example.com^</code> | Used by uBlock Origin, Pi-hole, AdGuard |
| DNSMasq | `address=/example.com/0.0.0.0`, `local=/example.com/`, `server=/example.com/` | Used by some router firmwares. A line may name several domains. `server=`/`local=` with a target (`/#`, `/10.0.0.1`) is a forward or an allow and is skipped |
| Plain Domains | `example.com` | One domain per line (HaGeZi `wildcard/*-onlydomains.txt`) |

Formats are recognised line by line, so a list may even mix them. Adblock rules that are not whole-domain blocks (`||x.com/path`, `$third-party`, `@@` exceptions), RPZ `rpz-passthru` allow entries, and RPZ IP/nameserver/client triggers (`*.rpz-ip`, `*.rpz-nsip`, `*.rpz-nsdname`, `*.rpz-client-ip`, which a `local-zone` cannot express) are skipped. If a download yields too few valid domains, the list is **skipped** and its previous version stays active.

### 4\. Hardware Tiers & Memory

Large lists (~400k+ domains) consume significant RAM. Match your list choice to your hardware:

| Hardware Tier | Firewalla Models | Recommended Unbound Cache | Max Domain Recommendation |
| :--- | :--- | :--- | :--- |
| **Entry** | Purple SE | 16m / 32m | **Avoid Big Lists** (Use Light only/may want to stick with built in lists) |
| **Mid** | Gold, Gold SE, Orange, Purple | 32m / 64m | Up to ~250k domains (HaGeZi PRO) |
| **High** | Gold Plus, Gold Pro | 128m / 256m | 400k+ domains (Big/Ultimate) |

Overlapping lists are de-duplicated: a domain is written only once, and a subdomain is dropped when its parent domain is already blocked (a `local-zone` blocks all subdomains). In testing, HaGeZi PRO + TIF medium + DoH + StevenBlack (678k domains) became 565k zones, and Unbound used about 250 MB RSS. The update also briefly starts a second, test Unbound with the same lists, so leave headroom for about twice that during an update. If memory does run out then, the kernel stops the test (or the de-duplication) rather than the Unbound that serves your network; the update ends with an error and the current lists stay.

* * *

## Installation & Configuration

### Step 1: Install Prerequisites

SSH into your Firewalla and ensure required tools are available:

    # NEVER run sudo apt upgrade - it will probably break your Firewalla
    # We will use the Firewalla written safe apt-get.sh instead
    # Install nano for editing (if not already installed)
    /home/pi/firewalla/scripts/apt-get.sh install nano

    # curl is already built into Firewalla.

### Step 2: Download the Update Script

Download the enhanced update script directly to your Firewalla:

    # Navigate to your home directory
    cd /home/pi
    
    # Download the script from this repository (-f: fail on an HTTP error
    # instead of saving the error page as the script)
    curl -fO https://raw.githubusercontent.com/upmcplanetracker/firewalla-huge-blocklists/main/update_dns.sh
    
    # Make it executable
    chmod +x /home/pi/update_dns.sh

**Review the script before running** (recommended):

    cat /home/pi/update_dns.sh

### Step 3: Set Up Your Blocklists (.env file)

The script uses a `.env` file to manage your blocklists. You have two options:

#### Option A: Let the script create it (Easiest)

Simply run the script once. It will create a template `blocklists.env` file at `/home/pi/.firewalla/config/blocklists.env`.

    sudo /home/pi/update_dns.sh

The script will show output like:

    [timestamp] ✓ Created .env configuration template at /home/pi/.firewalla/config/blocklists.env
    [timestamp] ℹ Please edit /home/pi/.firewalla/config/blocklists.env to customize your blocklists

**Important:** The script will **never overwrite** this file once it exists. Your edits are safe. The template is only written on a first run: if the file is missing while lists are installed (lost, or a typo in `--env`), the run stops with an error and changes nothing, instead of starting over with the default list.

#### Option B: Download the .env file directly

Download the pre-configured `blocklists.env` file from the repository:

    # Create the directory if it doesn't exist
    mkdir -p /home/pi/.firewalla/config
    
    # Download the .env file (-f: no error page saved as your config)
    curl -fo /home/pi/.firewalla/config/blocklists.env \
      https://raw.githubusercontent.com/upmcplanetracker/firewalla-huge-blocklists/main/blocklists.env

**Already have a `blocklists.env` from an older version?** Compare it with the current [`blocklists.env`](../blocklists.env) and replace any `hagezi/.../unbound/...` or `cdn.jsdelivr.net` URLs.

#### Edit the .env file

Whether you used Option A or B, edit the file to enable the lists you want:

    sudo nano /home/pi/.firewalla/config/blocklists.env

**.env file format:**

    LIST_NAME|URL|OUTPUT_FILE

Each line defines one blocklist. To enable a list, remove the `#` at the start of its line. To disable a list, add a `#` to comment it out. `OUTPUT_FILE` can be just a file name (`oisd_big.conf`) or a full path, but it must be inside `/home/pi/.firewalla/config/unbound_local/`, end in `.conf` and not start with a `.` (Unbound skips hidden files). Lists higher in the file win when de-duplicating, so put your main list first.

If a line is invalid (a typo in the URL, a stray character, a duplicate name), the script skips it, logs a warning, exits with status `2`, and **removes no lists at all on that run**, so a typo never silently deletes a list you still want. Fix the line and run it again.

An `OUTPUT_FILE` that already exists and holds your own Unbound settings (an allow file, logging or DoT options) counts as an invalid line: the script never replaces such a file. A list you once saved there by hand is taken over.

**Example with multiple lists enabled:**

    # OISD Big List (Recommended for High tier hardware)
    oisd_big|https://big.oisd.nl/unbound|oisd_big.conf
    
    # HaGeZi Multi PRO (plain domains, without subdomains)
    hagezi_pro|https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/pro-onlydomains.txt|hagezi_pro.conf
    
    # HaGeZi Threat Intelligence Feeds (plain domains)
    hagezi_tif|https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/tif-onlydomains.txt|hagezi_tif.conf
    
    # Steven Black's Hosts File (hosts format - auto-converts)
    stevenblack|https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts|stevenblack.conf

**Note:** The script automatically removes blocklist files that are no longer enabled in your `.env` file. If you comment out a list, its `.conf` file will be deleted on the next run (unless the file has invalid lines, see above). That includes the last one: with every installed list commented out, the next run removes them all. If the file names none of the installed lists any more (emptied, cut short, the last line deleted instead of commented out), the run stops with an error and they stay active.

### Step 4: Run the Script to Download Your Lists

Now run the script again to download all the lists you enabled:

    sudo /home/pi/update_dns.sh

The script will:

1.  Read your `.env` file
2.  Download each enabled list that [changed since the last run](#efficiency). A failed download, an HTML error page, or a list that shrank by more than half is rejected, and **that list's previous version stays active**
3.  Convert and validate every entry
4.  De-duplicate across lists and drop subdomains that are already covered
5.  Stop here if nothing changed (Unbound is not restarted, so its cache is kept)
6.  Test the new configuration with a temporary Unbound on port 18953, the same check the [DoT README](https://github.com/upmcplanetracker/firewalla-unbound-DoT-config/blob/main/docs/CONFIGURATION.md#test-the-config-before-restarting) describes. If it fails, nothing is changed
7.  Install the files, remove lists that are no longer in `.env`, and clean up leftovers from older versions (redundant `include:` lines and backup files that Unbound was loading from `unbound_local/`)
8.  Restart Unbound and check that a blocked domain really returns `0.0.0.0` on port 8953. If not, **everything is rolled back** automatically

**Verify the files were created:**

    ls -lh /home/pi/.firewalla/config/unbound_local/

### Step 5: Configure Unbound (Automatic!)

**Firewalla automatically includes all `.conf` files in the `unbound_local` directory.** You don't need to manually add `include:` lines for each blocklist. The script will also **automatically remove any old `include:` lines** from your `unbound_custom.conf` file that point to this directory.

If you need to customize Unbound settings (like cache size), change `unbound_custom.conf` the way the [DoT repo's installation steps](https://github.com/upmcplanetracker/firewalla-unbound-DoT-config/blob/main/docs/CONFIGURATION.md#installation) describe: edit a copy outside `unbound_local/`, then test and install it with `check_unbound_conf.sh --install`. Editing the live file directly is risky, because Firewalla can restart Unbound at any time.

Example settings:

    server:
        # Adjust these values based on your Hardware Tier from the table above
        msg-cache-size: 128m
        rrset-cache-size: 256m
        
        prefetch: yes
        prefetch-key: yes
    
        # Do NOT add include: lines for blocklists here!
        # Firewalla loads all .conf files in unbound_local automatically.

### Step 6: Check It Worked

The script restarts Unbound itself when something changed. Check the result:

    sudo /home/pi/update_dns.sh --status

### Step 7: Schedule Automatic Updates

**Do not use `sudo crontab -e`.** Firewalla rebuilds the crontab on every reboot and update, so those entries silently disappear. Firewalla's persistent place for your own jobs is `/home/pi/.firewalla/config/user_crontab`, which is merged into `pi`'s crontab at boot. The script manages that for you:

    # Daily at 04:17 (default)
    sudo /home/pi/update_dns.sh --install-cron

    # Or your own schedule (standard 5-field cron format)
    sudo /home/pi/update_dns.sh --install-cron "30 3 * * 0"

This writes the entry to `user_crontab`, activates it immediately in `pi`'s crontab (no Firewalla restart needed), and removes any old `update_dns.sh` entry from root's crontab. The job runs `sudo /home/pi/update_dns.sh --quiet`. Running it again replaces the schedule. With `--env FILE` the entry keeps that file. Other settings given as environment variables are not saved in the entry. To remove it:

    sudo /home/pi/update_dns.sh --remove-cron

The nightly run is silent. To hear about it when it fails, set up [alerts](#alerts-for-the-scheduled-run).

Daily is a good default: HaGeZi updates several times a day and OISD daily. When nothing changed, a run downloads and compares but does not restart Unbound.

* * *

## Script Features

The `update_dns.sh` script includes several safety and convenience features:

### Safety

*   **Last-good fallback** – a list that fails to download, returns HTML, has too few entries or shrinks by more than `MAX_SHRINK_PERCENT` (50%) keeps its previous version, so protection never drops
*   **No downgrade to http** – an `https://` list is never fetched over plain `http`, also when its server redirects there
*   **Size limit** – a download stops at `MAX_LIST_MB` (default 256 MB, also counted after decompression), so a broken or hostile server cannot fill the Firewalla's disk. The list keeps its previous version
*   **Strict validation** – nothing that could break Unbound's config is ever written. Single-label entries such as `com` are dropped too, because one would block a whole top-level domain (it is also what a line cut short by a truncated download looks like). Set `ALLOW_TLD=true` if you really use a TLD blocklist
*   **URL changes** – if you point an existing list name at a new URL, the shrink check is skipped for that run, since the old size says nothing about the new list
*   **Your own entries win** – a domain that a file of yours in `unbound_local/` defines (an allow such as blocktop's `00-blocktop-allow.conf`, a redirect) is left out of the generated lists. When two files define the same name, Unbound uses the one that sorts last (checked on 1.26.1), so a list used to override an allow in a `00-…` file. Allowing `example.com` allows that name and the subdomains no list names; a subdomain that a list blocks by name (`evil.example.com`) stays blocked unless you allow it too
*   **Config test before install** – a temporary Unbound must load the new files and actually block a test domain
*   **Atomic install + automatic rollback** – files are written to hidden temp files (`.name.tmp.PID`, which Unbound's `include: unbound_local/*` skips) and renamed into place, so Unbound never reads a half-written file. If Unbound does not come back healthy and blocking, all files are restored and Unbound is restarted
*   **No retry loop after a rollback** – an update that was rolled back is not installed again while its content is identical, so a bad update does not restart the live resolver twice on every run. It is retried as soon as a list changes, or with `--force`
*   **Stopped runs undo themselves** – Ctrl-C or `kill` in the middle of an install restores the previous files (and restarts Unbound on them if needed) before the script exits
*   **Interrupted runs are recovered** – if a run is killed (OOM killer, power cut, `kill -9`), the next run stops the test Unbound it left behind, deletes its work files (including half-written cache copies, and `--check-url` work directories older than an hour), and, if it was killed while installing, restores the previous files before updating again. If that run had already restarted Unbound with the files that are taken back, Unbound is restarted too, even when the new run then stops early. A run killed after its install was verified is not undone. A dropped SSH session does not stop a manual run; it finishes and logs to the log file. `--status` shows an interrupted install
*   **DoT-safe** – every generated file has its own `server:` clause; `unbound_custom.conf` is never changed except to remove `include:` lines older versions added
*   **Locking** – a manual run and the cron job never overlap
*   **Crontab-safe** – `user_crontab` is rewritten through a temp file in the same folder, and `pi`'s live crontab is only changed when it could be read, so a failed `crontab -l` can never wipe Firewalla's own jobs. If the other lines cannot be copied (full disk), nothing is written. A schedule is checked field by field before it is saved, because `cron` refuses a whole crontab for one bad line. Only this script's own entries are replaced or removed (its file name as a whole word, or the `# firewalla-huge-blocklists` tag)
*   **Respects the app** – if Unbound is not running (not selected in the app), the lists are installed but Unbound is not started

### Efficiency

*   **No pointless restarts** – Unbound restarts (and loses its cache) only when a list actually changed. `--force` overrides this
*   **No pointless downloads** – the script asks the server whether a list has changed (`ETag` and `Last-Modified`) and uses its cached copy if not. Servers that give neither are downloaded from every time, as before. To be safe, every list is downloaded in full once a week, and always with `--force`, for the lists named with `--only`, and after its URL, `ALLOW_TLD` or the script's version changed
*   **De-duplication and subdomain pruning** across all lists (`DEDUPE=false` to turn off)

### Visibility

*   **`--status`** – when each list last updated successfully, its size, the last result, whether a schedule exists, and Unbound's memory use
*   **Stale warnings** – the log warns when a list has not updated for `STALE_DAYS` (8) days
*   **Alerts** – a message to your phone (ntfy) or a webhook when the scheduled run fails; off by default, see [Alerts](#alerts-for-the-scheduled-run)
*   **Exit status** – `0` success, `2` finished but some lists failed (previous versions kept) or `blocklists.env` has invalid lines, `1` error (nothing changed or rolled back)
*   **Errors are always logged** – even an unexpected failure (for example a full disk) writes the failing line and command to the log before the script stops
*   **Detailed logging** to `/var/log/unbound_update.log` (rotated weekly, 4 kept); the whole run is logged even if the terminal or SSH session that started it goes away

### Options

    sudo /home/pi/update_dns.sh --help

| Option | What it does |
| :--- | :--- |
| `--help`, `--version` | Show the options, or the script's version |
| `--dry-run` | Download, convert and run the config test, but change nothing |
| `--quiet` | Log only to the log file (used by the cron job) |
| `--force` | Download everything, re-install and restart even if nothing changed |
| `--env FILE` | Use another `.env` file |
| `--status` | Show list ages, schedule and Unbound status |
| `--install-cron ["M H D M W"]` / `--remove-cron` | Manage the persistent schedule |
| `--uninstall` | Remove the lists, the schedule and the script's own files, see [Uninstall](#uninstall). `--yes` skips the question, `--dry-run` only shows what would go |
| `--test-notify` | Send a test [alert](#alerts-for-the-scheduled-run); no root needed |
| `--self-update` | Replace the script with its newest release, see [Updating the Script](#updating-the-script) |
| `--only NAME[,NAME]` | Re-download only these lists; the others keep their last-good copy (see [below](#machine-readable-interface)) |
| `--progress` | Also print one `##PROGRESS {json}` line per step of a run |
| `--status --json`, `--list-env`, `--validate`, `--check-url URL` | JSON output for other tools; no root needed, nothing is changed |

Advanced settings are environment variables, e.g. `sudo MAX_SHRINK_PERCENT=80 /home/pi/update_dns.sh`: `MIN_ENTRIES`, `MAX_LIST_MB`, `MAX_SHRINK_PERCENT`, `DEDUPE`, `ALLOW_TLD`, `BLOCK_ACTION` (`always_null`, `always_nxdomain`, `always_refuse`; keep `always_null` if you use the monitoring commands), `CONFIG_TEST`, `CONFIG_TEST_PORT`, `CONFIG_TEST_TIMEOUT`, `VERIFY_TIMEOUT`, `STALE_DAYS`, `MAX_RETRIES`, `RETRY_DELAY`, `CHECK_MAX_MB`, `CHECK_MAX_TIME`. Number settings must be whole numbers in a sensible range (`MAX_SHRINK_PERCENT` 0-100, timeouts 1-3600 s, ports 1-65535; `RETRY_DELAY` may be a fraction such as `0.5`); `2m`, `1.5` or a word stops the script before it changes anything, with the setting named. On/off settings (`DEDUPE`, `ALLOW_TLD`, `CONFIG_TEST`, `DRY_RUN`, `QUIET`, `FORCE`) accept `on`/`off`, `true`/`false`, `yes`/`no`, `y`/`n`, `1`/`0` or `enable`/`disable`, in any case; anything else stops the script before it changes anything. Downloaded lists are cached in `/home/pi/.firewalla/config/huge_blocklists/` together with the state file, the backup of the last install, and three small markers: `install.pending` (an install is in progress or was interrupted), `restart.pending` (Unbound still has to be restarted on restored files) and `rolled_back.sum` (the last update was rolled back). With [alerts](#alerts-for-the-scheduled-run) on, `notify_sent` holds the ones that are still open.

* * *

## Machine-readable interface

Optional. Everything above works without it, and nothing here changes what a normal run does or prints. It exists so another tool, for example [firewalla-unbound-blocktop](https://github.com/upmcplanetracker/firewalla-unbound-blocktop) (v2.0.0 and newer, optional `LIST_MANAGE=on`), can drive the script over SSH without parsing text meant for people. Nothing in this repository depends on any such tool: without them, and without `--progress`, the script prints and does exactly what it always did.

JSON goes to stdout and always contains `"schema": 1`. Within a schema version fields are only added, never renamed or removed, and progress phases and fields may be added too. blocktop ignores what it does not know, so script updates that keep `"schema": 1` need no blocktop update. Only raise `JSON_SCHEMA` for an incompatible change: blocktop refuses a higher schema. Run the read-only options as `pi` (no `sudo`); an update needs `sudo`.

| Option | Root | Result |
| :--- | :--- | :--- |
| `--status --json` | no | Same facts as `--status`: version, Unbound state, last run, `pending_install`, `rolled_back`, `running` (another run holds the lock), schedule, and one entry per enabled list (`name`, `url`, `output`, `last_success`, `entries`, `age_days`, `stale`, `result`) |
| `--list-env [--env FILE]` | no | Every line of `blocklists.env`, classified: `list`, `disabled` (a commented-out line that is a valid list, such as the lists in the shipped template), `error`, `comment`, `blank`. Lists carry `name`, `url`, `output` and the comment right above them as `description` |
| `--validate [--env FILE]` | no | `{"ok": …, "enabled": N, "errors": [{"line": N, "error": "…"}]}`. Exit `0` valid, `2` invalid lines, `1` file unreadable. Uses the very same checks as a real run, so what it accepts is what an update will load |
| `--check-url URL` | no | Downloads the URL (at most `CHECK_MAX_MB`, default 64; each attempt at most `CHECK_MAX_TIME` seconds, default 600, `MAX_RETRIES` attempts) and reports bytes, detected formats (`hosts`, `adblock`, `plain`, …), domains after conversion, a short sample and a verdict. Exit `0` usable, `2` not usable (HTML page, too few domains, download failed). Installs nothing |
| `--only NAME[,NAME]` | yes | A normal update, except the other lists are not downloaded: their cached last-good copy is used, so de-duplication, the config test, install, verification and rollback all work on the complete set. A list that has never been installed, or whose URL changed since its cached copy was downloaded, is downloaded anyway. An unknown name stops the run before anything changes |
| `--progress` | yes | A normal update that also prints `##PROGRESS {json}` lines |

### Progress events

With `--progress` every step of an update also prints one line starting with `##PROGRESS ` followed by a JSON object. The normal log output is unchanged and still follows (without `--quiet`), so a person watching sees what they always saw. Phases come in this order:

| `phase` | Events |
| :--- | :--- |
| `lock`, `recover` | `state`: `start`, `done` |
| `fetch` | `state` `start` / `done` for the phase (`n` lists), and per list `list`, `i`, `n`, `state` (`start`, `ok`, `kept` = failed but previous version kept, `failed`, `skipped` = not selected by `--only`), `domains`, `prev`, `reason`, and `unchanged` (1) when the server said the list has not changed, so it was not downloaded |
| `build` | `start`, `done` (conversion and de-duplication) |
| `plan` | `done` with `changes`, `removes`, `legacy`, then one `item` per file with `action` (`add`, `update`, `remove`) and `file` |
| `test` | `start`, `done`, or `failed` (the throwaway Unbound) |
| `install` | `start`, `done`, `failed` |
| `restart`, `verify` | `start`, `done`; `restart` is `skipped` when Unbound is not running; `verify` can be `failed`, followed by `rollback` `start` |
| `done` | Always the last event: `exit` (0, 1 or 2), `outcome` and `changed` (1 if new files were installed and verified) |

`outcome` is one of `updated`, `unchanged`, `dry_run`, `partial` (exit 2: a list failed or `blocklists.env` has invalid lines), `rolled_back`, `test_failed`, `install_failed`, `skipped_rolled_back`, `ok` or `failed`. Example:

    ##PROGRESS {"phase":"fetch","list":"oisd_big","i":1,"n":2,"state":"ok","domains":251234,"prev":249870}
    ##PROGRESS {"phase":"done","exit":0,"outcome":"updated","changed":1}

An update keeps running if the SSH session that started it drops (the script ignores `HUP` and `PIPE`); `--status --json` shows `"running": true` until it ends.

## Testing & Verification

### Test Your Blocklist

Since Firewalla's DNS Booster intercepts DNS queries, you should test your blocklist using one of these methods:

**Option 1: Query Unbound Directly (Most Reliable)**

Firewalla's Unbound listens on `127.0.0.1` port **8953** (port 53 is dnsmasq):

    dig @127.0.0.1 -p 8953 ad.doubleclick.net +short

**Option 2: Test a Domain That's Definitely in OISD**

    # OISD definitely blocks these domains
    nslookup ad.doubleclick.net
    nslookup doubleclick.net
    nslookup googleadservices.com

**Option 3: Check the Blocklist File Directly**

    # See if a domain is in the list
    grep "doubleclick" /home/pi/.firewalla/config/unbound_local/oisd_big.conf

**Success:** If querying Unbound directly, you should see `0.0.0.0`.  
**Failure:** If you see a real IP address, the blocklist is not loading correctly (or the domain is not on your lists).

### Verify Blocklist is Loaded in Unbound

    # Check Unbound status
    sudo systemctl status unbound
    
    # Count entries in the blocklist
    grep -c "local-zone:" /home/pi/.firewalla/config/unbound_local/oisd_big.conf

### Verify Blocklist Sizes

    # Count domains in each list
    for file in /home/pi/.firewalla/config/unbound_local/*.conf; do
        if [[ "$file" != *"unbound_custom.conf" && "$file" != *"unbound_local.conf" ]]; then
            echo "$(basename "$file"): $(grep -c 'local-zone:' "$file") entries"
        fi
    done

### Check Unbound Logs

If something isn't working, check the Unbound logs:

    sudo journalctl -u unbound -n 50

### Check Update Logs

View the script's activity log:

    # View entire log
    cat /var/log/unbound_update.log
    
    # View last 20 lines
    tail -20 /var/log/unbound_update.log
    
    # Follow log in real-time
    tail -f /var/log/unbound_update.log

* * *

## Rescue Your Firewalla

If Unbound fails to start after an update, your internet may stop working. Here's how to recover:

### Option 1: Use the Script's Auto-Restore

The script tests every new configuration before installing it, and if Unbound still does not come back healthy it restores the previous files and restarts Unbound automatically. The previous versions of the last update are kept in `/home/pi/.firewalla/config/huge_blocklists/backup/`. If a run was killed half-way through an install, simply run the script again: it restores those files first. Check the logs:

    tail -50 /var/log/unbound_update.log

### Option 2: Manually Remove Problematic Lists

If the script couldn't recover automatically:

    # 1. Move all generated blocklist files out of the directory
    #    (this leaves your DoT unbound_custom.conf in place)
    sudo mkdir /tmp/unbound_backup
    grep -l "Generated by update_dns.sh" /home/pi/.firewalla/config/unbound_local/* \
      | xargs -r sudo mv -t /tmp/unbound_backup/
    
    # 2. Restart Unbound (should start with default config)
    sudo systemctl restart unbound
    
    # 3. Check if Unbound is running
    sudo systemctl status unbound
    
    # 4. If it's running, troubleshoot by adding lists back one by one
    # Move files back one at a time and restart Unbound after each

### Option 3: Fix Invalid Include Lines

If the script somehow didn't clean up old `include:` lines:

    # Check for include lines in unbound_custom.conf
    grep "^include:" /home/pi/.firewalla/config/unbound_local/unbound_custom.conf
    
    # Remove all include lines pointing to unbound_local
    sudo sed -i '/^include:.*unbound_local/d' /home/pi/.firewalla/config/unbound_local/unbound_custom.conf

### Option 4: Remove Specific Invalid Blocklist

If you know which list is causing the problem:

    # Remove the problem file (replace with actual filename)
    sudo rm /home/pi/.firewalla/config/unbound_local/problem_list.conf
    
    # Restart Unbound
    sudo systemctl restart unbound

### Option 5: Start Fresh

As long as Unbound still runs, `sudo /home/pi/update_dns.sh --uninstall` does this for you (see [Uninstall](#uninstall)); then run the script again. If nothing works:

    # 1. Disable all blocklists in .env
    sudo nano /home/pi/.firewalla/config/blocklists.env
    # Comment out ALL lines by adding # at the start of each
    
    # 2. Clean up all generated blocklist files (only files this script
    #    wrote; a plain "rm *.conf" would also delete your DoT
    #    unbound_custom.conf)
    grep -l "Generated by update_dns.sh" /home/pi/.firewalla/config/unbound_local/*.conf \
      | xargs -r sudo rm -f
    
    # 3. Restart Unbound
    sudo systemctl restart unbound
    
    # 4. Re-enable lists one by one in .env and run the script

* * *

## Customization

### Adding a New Blocklist

To add a new blocklist, simply edit your `.env` file:

    sudo nano /home/pi/.firewalla/config/blocklists.env

Add a new line with the format:

    list_name|https://url-to-your-list|/home/pi/.firewalla/config/unbound_local/your_list.conf

The script will auto-detect the format (RPZ, hosts, adblock, wildcard, etc.) and convert it.

Run the script again to download the new list:

    sudo /home/pi/update_dns.sh

### Removing a Blocklist

To remove a blocklist, either:

1.  Comment it out in the `.env` file by adding `#` at the start of the line, OR
2.  Delete the line entirely

The script will automatically delete the corresponding `.conf` file on the next run. To remove your **last** list, comment it out: a file that no longer names any installed list is taken for a damaged one, and nothing is removed.

### Popular Blocklist URLs

| List Name | URL | Size | Recommended Hardware |
| :--- | :--- | :--- | :--- |
| OISD Big | `https://big.oisd.nl/unbound` | ~250k+ | High |
| HaGeZi Multi PRO | `https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/pro-onlydomains.txt` | ~240k | Mid |
| HaGeZi Multi ULTIMATE | `https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/ultimate-onlydomains.txt` | ~310k | High |
| HaGeZi TIF (full) | `https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/tif-onlydomains.txt` | ~870k | High |
| HaGeZi TIF (medium) | `https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/tif.medium-onlydomains.txt` | ~260k | Mid/High |
| HaGeZi DoH/VPN/Proxy bypass | `https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/doh-vpn-proxy-bypass-onlydomains.txt` | ~15k | Any |
| Steven Black's Hosts | `https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts` | ~85k | Mid/High |

Sizes as of December 2026; `--check-url URL` shows the current one. HaGeZi publishes no Unbound format; the `wildcard/*-onlydomains.txt` files are the smallest equivalent because subdomains of listed domains are already removed.

> **Note:** The OISD Light list is already built into Firewalla's standard protection (listed in the app as just OISD) and does not need to be added manually.

* * *

## Whitelisting

### How to Whitelist

**App Rules Override Everything:**

If an external list blocks a site you need:

1.  Open the Firewalla App
2.  Tap **Rules** -> **Add Rule**
3.  Target: The domain you want to allow
4.  Action: **Allow**

**Why this works:** The Firewalla DNS Booster sees your traffic first. If it sees an "Allow" rule, it resolves the IP immediately and never forwards the request to Unbound's blocklist.

**Unbound-level allow (optional):** a `local-zone: "example.com." transparent` line in a file of your own in `unbound_local/` (e.g. `00-blocktop-allow.conf`, starting with `server:`) unblocks a name in Unbound itself. This script never touches files it didn't generate, so the allow survives every update, and from v3.2.7 the next update also leaves that name out of the generated lists, so the allow holds whatever the file order. [blocktop](#working-with-firewalla-unbound-blocktop)'s drill-down prints these commands for any blocked domain and lists your allows; with `LIST_MANAGE=on` it can also run them for you and undo them.

* * *

## Troubleshooting

### Unbound won't start after adding the list

Check these common issues:

    # Check if any blocklist files exist
    ls -la /home/pi/.firewalla/config/unbound_local/*.conf
    
    # Check if any file has content
    head -20 /home/pi/.firewalla/config/unbound_local/oisd_big.conf
    
    # Check Unbound logs for errors
    sudo journalctl -u unbound -n 50
    
    # Check if there are empty domain entries in any file
    grep -E "local-zone:[[:space:]]*$" /home/pi/.firewalla/config/unbound_local/*.conf

### A list shows "failed" in `--status`

The previous version of that list is still active. The log says why:

    grep -A3 "✗" /var/log/unbound_update.log | tail -20

Common causes: the URL changed (the log prints a hint for known cases such as HaGeZi's non-existent `unbound/` folder and jsDelivr's size limit), the provider was briefly down, or the list really did shrink by more than 50% (raise `MAX_SHRINK_PERCENT` for one run if that was intended).

### The update script fails with "Download was empty"

    # Check your internet connection
    ping -c 4 8.8.8.8
    
    # Try downloading manually
    curl -v https://big.oisd.nl/unbound
    
    # The list provider may be temporarily unavailable - the script will keep your current list

### "Permission denied" when running the script

    # Make the script executable
    chmod +x /home/pi/update_dns.sh
    
    # Check ownership
    ls -la /home/pi/update_dns.sh
    
    # If needed, change owner
    sudo chown pi:pi /home/pi/update_dns.sh

### No valid lists found in .env file

    # Check your .env file
    cat /home/pi/.firewalla/config/blocklists.env
    
    # Make sure you have uncommented at least one list
    # Lines should not start with #
    # Format should be: NAME|URL|OUTPUT_FILE

### The script downloaded HTML instead of the list

*   The script automatically detects this and won't install it
*   Check the URL is correct
*   Some providers may have changed their URL format

### Lists are not updating automatically

    # Shows the schedule and when each list last updated
    sudo /home/pi/update_dns.sh --status

    # The persistent entry Firewalla merges into pi's crontab at boot
    cat /home/pi/.firewalla/config/user_crontab

    # What is active right now
    crontab -l

If there is no entry, run `sudo /home/pi/update_dns.sh --install-cron`. Entries added with `sudo crontab -e` disappear on every reboot or Firewalla update.

### "Not retrying an update that was already rolled back"

The last update made Unbound unhealthy and was rolled back, and the lists have not changed since, so installing them again would fail the same way. The log of the earlier run (`grep -B5 "rolled back" /var/log/unbound_update.log`) says why. Fix the cause, then run `sudo /home/pi/update_dns.sh --force`. Otherwise the script tries again on its own as soon as a list changes.

### "Keeping X.conf: blocklists.env has N invalid line(s)"

A line in `blocklists.env` could not be read, so the script did not remove any list, in case the bad line is one you still want. The warnings just above it in the log name the line. Fix it and run the script again.

### "only N domains (minimum 100)"

The download contained almost no valid domains, so the list was skipped and its previous version kept. To fix:

1.  Check the URL is correct
2.  Make sure the list contains domain names (not just IP addresses)
3.  Try a different URL from the same provider (for HaGeZi a `wildcard/...-onlydomains.txt` file)

### "Connection refused" when testing DNS

Make sure you query port 8953 (`dig @127.0.0.1 -p 8953 ...`). Port 53 on the Firewalla is dnsmasq, not Unbound. You can also verify the files directly:

    # Check if the blocklist has entries
    grep -c "local-zone:" /home/pi/.firewalla/config/unbound_local/oisd_big.conf
    
    # Check if a specific domain is in the list
    grep "example.com" /home/pi/.firewalla/config/unbound_local/oisd_big.conf

* * *

## Monitoring

### Check Update History

The quickest overview:

    sudo /home/pi/update_dns.sh --status

The script logs all activity to `/var/log/unbound_update.log`:

    # View the log
    cat /var/log/unbound_update.log
    
    # See when updates ran
    grep "Starting Unbound blocklist update" /var/log/unbound_update.log
    
    # Check for errors
    grep ERROR /var/log/unbound_update.log
    
    # See which lists were updated or failed
    grep -E "✓ .*domains|✗" /var/log/unbound_update.log

### Alerts for the scheduled run

Without them you only notice a failing nightly run when you look at `--status`. Create `/home/pi/.firewalla/config/blocklists-notify.conf`:

    NOTIFY_URL=https://ntfy.sh/your-topic

Then protect it and send a test message:

    chmod 600 /home/pi/.firewalla/config/blocklists-notify.conf
    /home/pi/update_dns.sh --test-notify

| Setting | Default | Meaning |
| :--- | :--- | :--- |
| `NOTIFY_URL` | none (alerts off) | An [ntfy](https://ntfy.sh/) topic or a webhook. An ntfy topic works like a password: choose one nobody can guess |
| `NOTIFY_KIND` | `ntfy` | `ntfy`, or `webhook` for a JSON POST with `key`, `title`, `message`, `state` (`firing` or `resolved`) and `source` |
| `NOTIFY_TOKEN` | none | Sent as `Authorization: Bearer ...`, if your server needs one |
| `NOTIFY_COOLDOWN_HOURS` | `20` | A problem that lasts is sent again after this many hours (1-720), so a daily run repeats it once a day |
| `NOTIFY_NAME` | none | With [several Firewallas](#several-firewallas): this one's name. The title becomes `Firewalla (Office): ...`, and the webhook JSON gets a `firewalla` field. Up to 32 letters, digits, spaces and `. _ ' ( ) -` (script 3.5.0+) |

| Alert (`key`) | When |
| :--- | :--- |
| `lists_update` | The run failed, did not pass the config test or was rolled back. The message gives the reason, and says so if Unbound has not come back |
| `lists_env` | `blocklists.env` has invalid lines |
| `lists_stale` | A list has had no successful download for `STALE_DAYS` (8) days, or never had one. A single failed download is no alert |

- Only the scheduled run (`--quiet`) sends alerts. When you start the script yourself you see the result.
- When a problem is over, the next scheduled run sends one "resolved" message.
- The file is read line by line and never executed. A wrong value turns the alerts off with a warning in the log and in `--status`; it never stops an update.
- `--status` and the log show only the server, not the topic or the token. Redirects are not followed; use the final address.
- If DNS on the Firewalla itself is down, a message to a server on the internet can't leave. It is tried again by the next scheduled run.
- blocktop with `LIST_MANAGE=on` sends the same alerts. Use one of the two, or set `NOTIFY_LISTS=off` in blocktop.

### Several Firewallas

The script takes care of the box it runs on and knows nothing about others. Install it on each one, with its own `blocklists.env`, schedule and alerts:

- **Same lists everywhere?** Copy `blocklists.env` over and run the script there. Check the [hardware tier](#4-hardware-tiers--memory) of the smaller box first.
- **Alerts:** give each box a `NOTIFY_NAME`, or messages to the same topic look alike.
- **Dashboard:** one blocktop (v2.8.0+) shows them all, see [below](#working-with-firewalla-unbound-blocktop).

### Monitor Memory Usage

If you're using large lists, monitor your Firewalla's memory:

    free -h

### View Block Statistics

For a dashboard of what's blocked and by which list, see [Working with blocktop](#working-with-firewalla-unbound-blocktop). By hand: external blocklists don't show in the Firewalla app, but you can count entries:

    # Count domains in each list
    for file in /home/pi/.firewalla/config/unbound_local/*.conf; do
        if [[ "$file" != *"unbound_custom.conf" && "$file" != *"unbound_local.conf" ]]; then
            echo "$(basename "$file"): $(grep -c 'local-zone:' "$file") entries"
        fi
    done
    
    # Compare with previous counts from logs
    grep "previously" /var/log/unbound_update.log

The `journalctl` commands below only work while Unbound logs to syslog (the default). If you use blocktop's logging add-on (`use-syslog: no`, `logfile: /log/blocktop/blocks.log`), block lines go to that file instead: replace `sudo journalctl -u unbound … --no-pager` with `cat /log/blocktop/blocks.log`, and `sudo journalctl -u unbound -f -o cat` with `tail -F /log/blocktop/blocks.log` (`-F` follows the file across blocktop's rotations). By default blocktop rotates and deletes it after pulling, so it only holds recent blocks.

View the top 40 weekly blocks:
```
sudo journalctl -u unbound --since "7 days ago" --no-pager \
  | grep -F "always_null" \
  | awk '{for(i=1;i<=NF;i++) if($i=="info:") print $(i+1)}' \
  | sort | uniq -c | sort -nr | head -n 40
```
View the top 20 daily blocks:
```
sudo journalctl -u unbound --since "24 hours ago" --no-pager \
  | grep -F "always_null" \
  | awk '{for(i=1;i<=NF;i++) if($i=="info:") print $(i+1)}' \
  | sort | uniq -c | sort -nr | head -n 20
```
View blocks as they happen:
```
sudo journalctl -u unbound -f -o cat \
  | grep --line-buffered always_null \
  | awk '{count++; print strftime("%H:%M:%S"), count, $0; fflush()}'
```

### Working with firewalla-unbound-blocktop

[firewalla-unbound-blocktop](https://github.com/upmcplanetracker/firewalla-unbound-blocktop) is the monitoring side of this script. It runs in a container on another host, pulls Unbound's block log over SSH and shows top blocked domains (1h/24h/7d/30d), a live view, a "newly blocked" view, **blocks per list**, and optionally which device each block came from.

| | This script | blocktop |
|---|---|---|
| Runs | On the Firewalla (as root, from `pi`'s crontab) | On another Linux host (container) |
| Job | Download, convert, de-duplicate, test and load the lists | Show what was blocked and by which list |
| Touches `unbound_local/` | Writes the list `.conf` files | Only reads them (plus its own logging add-on, which you create once). With the optional `LIST_MANAGE=on` it also edits `blocklists.env` and runs this script; the script still writes every list file |
| Needs the other? | No | No: without these files every block shows as "unlisted" |

How blocktop uses what this script writes:

- It finds every `*.conf` in `unbound_local/` and re-reads a file only when it changes (once a day after the cron run). Files without block zones (`unbound_local.conf`, `unbound_custom.conf`, redirects, its own files) are ignored, and so are this script's temp files.
- The **list name** comes from the `# List:` header, which is the `LIST_NAME` in `blocklists.env`. Names you choose there are what blocktop shows (up to 64 characters; a longer name shows as the file name). `# Source:` and `# Entries:` appear in its Health view.
- Keep `OUTPUT_FILE` names to 128 characters and don't start them with `-`: blocktop skips such files, and their blocks show as "unlisted".
- Each block is matched to a list by its zone, and that happens when you view data, so past blocks are labelled too and labels follow your changes. Enabling a list shows it at the next pull. Disabling one keeps it as "removed" for blocktop's retention period. Renaming one starts a new name.
- **`DEDUPE=true` (default):** each domain is in only one file, the first list in `blocklists.env` that has it. blocktop's numbers are then "what each list adds in your order". To see what a list catches on its own, move it to the top for a day. With `DEDUPE=false`, blocktop shows overlaps, and credits the file that sorts last, because Unbound uses the last definition of a zone. That is file-name order, not `blocklists.env` order.
- `BLOCK_ACTION` `always_null`, `always_nxdomain` and `always_refuse` all count as blocks.
- RPZ-format lists are converted to `local-zone` files here, so blocktop attributes them like any other list. blocktop does not read RPZ zones you load into Unbound yourself (`rpz:` clauses).
- Big lists are fine: blocktop streams the zones into its database in batches (its container has a 256 MB memory limit, for one Firewalla) and skips files over its `LIST_MAX_MB` (256 MB).

**Several Firewallas (blocktop v2.8.0+):** `FW2_HOST` and so on add more boxes to one blocktop, and `w` switches between them. Lists, blocks and, with `LIST_MANAGE=on`, changes are separate for each: an edit or update goes to the Firewalla on screen, never to all. If the script or `blocklists.env` is somewhere else on one of them, set `FW2_LIST_SCRIPT` or `FW2_LIST_ENV_FILE`; `FW2_LIST_MANAGE=off` leaves one out. See [Several Firewallas](https://github.com/upmcplanetracker/firewalla-unbound-blocktop/blob/main/docs/CONFIG.md#several-firewallas).

Setup and details: blocktop's [README](https://github.com/upmcplanetracker/firewalla-unbound-blocktop#readme) and [Blocklists doc](https://github.com/upmcplanetracker/firewalla-unbound-blocktop/blob/main/docs/BLOCKLISTS.md).

#### Managing lists from blocktop (v2.0.0, optional)

With `LIST_MANAGE=on` (off by default) blocktop's `6 Lists` screen can change `blocklists.env` and run updates. It is a remote control: this script keeps owning the file format and every safety step (temporary-Unbound test, atomic install, rollback), and it stays usable from cron or by hand exactly as before. It needs this script at **v3.2.0 or newer** (the minimum; later versions work with no blocktop update while `"schema"` is 1, see [Machine-readable interface](#machine-readable-interface)) and uses only the [machine-readable options](#machine-readable-interface): `--status --json` and `--list-env` (lists and state), `--validate` (the check before a change is accepted), `--check-url` (the "is this URL a usable list?" button), `sudo -n update_dns.sh [--dry-run] [--force] [--only NAME[,NAME]] --progress` for updates, and `sudo -n update_dns.sh --install-cron "<5 fields>"` / `--remove-cron` for the schedule, so the SSH user needs passwordless `sudo` for the script (check with `sudo -n true`).

What you may notice on the Firewalla:

- **`blocklists.env` is replaced as a whole file**, never edited in place: blocktop writes `blocklists.env.new.<random>`, runs `--validate --env` on it, and only then swaps it in, if the file is still the one it started from (a hand edit made meanwhile is never overwritten; blocktop asks to reload). The previous file is kept as `blocklists.env.bak.<epoch>`, newest 10 (blocktop's `LIST_ENV_BACKUPS`). Both are safe to delete; this script ignores them.
- **Your layout is kept.** Enable/disable adds or removes the leading `# `. Adding appends after the last list line (an optional description becomes `# ` comment lines above it). Moving a list swaps it with its neighbour, comments included. Deleting removes the line and the comment lines directly above it (a blank line stops that). Everything else stays byte for byte.
- **Order matters** with `DEDUPE=true`: moving a list changes which list is credited for a domain several lists share, and takes effect at the next update.
- **Edits take effect at the next update**, which blocktop starts on request or you leave to cron. `s` (one list) runs `--only`: the other lists use their cached copy, so de-duplication, the test, install and rollback still see the complete set.
- **Dry-run preview.** `D` runs `--dry-run --progress` and blocktop turns the result into a preview (lists that grow or shrink, net zones, files that would be added, replaced or removed, lists that failed). `A` then runs the same update for real.
- **The schedule is this script's own cron entry.** blocktop's `T` dialog runs `--install-cron` or `--remove-cron`, so there is only ever one schedule (the line in Firewalla's `user_crontab`, default `17 4 * * *`), whether you set it there or here. `--status` shows it either way. blocktop has no scheduler of its own, so nothing updates twice.
- **Allow from the drill-down.** With management on, blocktop can add a name to its allow file (and allow it in the running Unbound) or remove the line again. It only touches that file, which this script never writes.
- **One run at a time.** The script's lock applies: an update from blocktop while cron's is running stops with "Another update_dns.sh run is in progress" and can be retried. A run keeps going if blocktop's SSH session drops.
- **Duration.** A normal update takes a few minutes; the first installation is the long one.


* * *

## Updating the Script

    /home/pi/update_dns.sh --self-update

This replaces the script with its newest release, if there is one. The download has to match GitHub's checksum for that release, be valid bash and carry the right version. The old version stays next to it as `update_dns.sh.previous`, and a run in progress is not disturbed. `blocklists.env`, the schedule and the installed lists stay as they are. Nothing updates by itself.

Versions before 3.4.0 don't have `--self-update`. Update them once by hand:

    cd /home/pi
    
    # Backup current script
    cp update_dns.sh update_dns.sh.backup
    
    # Download the new version next to the old one, check it is complete,
    # then swap it in with one rename. Never download over update_dns.sh
    # directly: bash reads a script while it runs it, so a cron run in
    # progress would continue with the new file's bytes.
    curl -fsSL -o update_dns.sh.new https://raw.githubusercontent.com/upmcplanetracker/firewalla-huge-blocklists/main/update_dns.sh
    bash -n update_dns.sh.new && chmod +x update_dns.sh.new && mv -f update_dns.sh.new update_dns.sh
    
    # Test the new version
    sudo /home/pi/update_dns.sh --dry-run

    # Make sure the schedule uses the persistent user_crontab
    sudo /home/pi/update_dns.sh --install-cron

* * *

## Uninstall

    # See what would go
    sudo /home/pi/update_dns.sh --uninstall --dry-run

    # Do it (asks first)
    sudo /home/pi/update_dns.sh --uninstall

It removes the schedule, every list this script installed, its cache, backup and state, and the log rotation. The lists go the same way they came: tested with a temporary Unbound, then removed and checked, and put back if Unbound does not come back healthy.

- The schedule goes first, so a nightly run can't bring the lists back if something stops the uninstall. If it stops, run `--uninstall` again.
- **These stay**, and the script lists them: `blocklists.env` and its backups, `blocklists-notify.conf`, the log, `update_dns.sh` itself (and `update_dns.sh.previous`), and every file in `unbound_local/` that this script did not write (such as your DoT settings and blocktop's allow file).
- In a script or without a terminal, add `--yes`.
- With blocktop, set `LIST_MANAGE=off` too, or its Lists screen can install them again.

* * *

## Important Notes

*   **Backup your configuration** before making changes
*   **Test thoroughly** after any change
*   **Monitor your system** for memory usage when using large lists
*   **Keep DNS Booster ON** – it's required for proper operation
*   **Managed over SSH** – these lists won't appear in the Firewalla app
*   **Check logs** if something doesn't work – `/var/log/unbound_update.log`
*   **Your .env file is safe** – the script will never overwrite it
*   **Firewalla auto-loads every file in `unbound_local/`** – no `include:` lines needed, and never keep backups there (Unbound would load them too)
*   **The script auto-cleans up** old lists and redundant includes

* * *

## Additional Resources

*   [Firewalla Unbound Configuration](https://github.com/upmcplanetracker/firewalla-unbound-DoT-config) – Configure Unbound cache size
*   [OISD Blocklist](https://oisd.nl/) – The default list used in this guide
*   [HaGeZi Blocklists](https://github.com/hagezi/dns-blocklists) – Alternative blocklist provider
*   [Firewalla Community](https://community.firewalla.com/) – Get help from other users

* * *

## Contributing

Found a bug or have an improvement? Run the tests first (`sudo tests/run_tests.sh` on any Linux box with `unbound`, `dnsutils` and `python3`; `tests/run_tests.sh unit` needs nothing). CI runs the same tests and ShellCheck on every pull request. Then feel free to:

*   Open an issue
*   Submit a pull request
*   Suggest new features

* * *

## Disclaimer

Not affiliated with or endorsed by Firewalla, OISD, or any other organization. Use at your own risk. Always backup your configuration before making changes.
