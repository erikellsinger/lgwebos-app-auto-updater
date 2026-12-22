# app-updates — auto-updating homebrew apps on a rooted webOS TV

A small bash script that mirrors what Homebrew Channel does per app: fetch the
repo manifests, compare versions against what's installed, download the newer
`.ipk`, verify its sha256, and install it through the same install service
(`com.webos.appInstallService/dev/install`). When something updates (or fails),
it can pop a toast on the TV and send a push notification to a Gotify server.

## Safety design

- **Whitelist only**: `--apply` refuses to run with an empty WHITELIST. Nothing
  updates until you opt each app in, one line in the config.
- **Never touches Homebrew Channel** (`org.webosbrew.hbchannel`) or its Updater
  (`org.webosbrew.safeupdate`), hardcoded exclusion. HBC self-updates have a
  history of root-loss bugs.
- **sha256 verification** of every downloaded ipk against the hash in the repo
  manifest, same check HBC performs.
- **Waits for the real result**: 0.3.3 subscribes to the install service and
  waits for the terminal `installed` state. It does not treat the initial
  `returnValue:true` as success, and it does not delete the ipk while
  `appinstalld` is still reading it.
- **Space preflight**: before installing, it computes the unpacked size from
  `data.tar.gz` and refuses the update when `/media/developer/apps` lacks that
  space plus a configurable reserve (`MIN_FREE_MB`, default 32).
- **Stale-state repair**: if a previous failed install left the package
  registered at the new version as `half-installed`, 0.3.3 removes only that
  package's status stanza, after backing up the database to
  `status.before-app-updates`.
- **`--check` first**: reports available updates without installing anything.
  Use it manually as your "updates page" any time.

## Install (on the TV, over SSH)

```sh
opkg install jq curl cron

# copy app-updates.sh and app-updates.conf.example over, e.g.
# from your PC:
#   scp app-updates.sh app-updates.conf.example root@TV_IP:/tmp/
cp /tmp/app-updates.sh /opt/bin/app-updates.sh && chmod 755 /opt/bin/app-updates.sh
cp /tmp/app-updates.conf.example /opt/etc/app-updates.conf && chmod 600 /opt/etc/app-updates.conf

# edit the config: set your Gotify URL + token, adjust WHITELIST
nano /opt/etc/app-updates.conf
```

## First run

```sh
# discover the app ids on your TV
app-updates.sh --list-installed

# see what would update (installs nothing)
app-updates.sh --check

# then, once the whitelist looks right:
app-updates.sh --apply
```

Watch the log at `/opt/var/log/app-updates.log`. It is bounded: past 256 KiB the oldest content is discarded in place (only the most recent bytes are kept); override with `LOG_MAX_BYTES` in the config.

### Install safety knobs

These are optional config overrides:

```sh
INSTALL_TIMEOUT_MS="300000"   # 5 minutes per package
MIN_FREE_MB="32"              # reserve kept free on /media/developer/apps
MIN_TMP_MB="256"              # minimum free space in /tmp for downloads
REPAIR_STALE_STATE="yes"      # repair half-installed opkg records
KEEP_FAILED_IPK="yes"         # keep /tmp/app-updates/failed-<id>.ipk
```

The working ipk is staged in `/tmp/app-updates`, not on the small appstore
partition. A failed package is kept there for manual retry until the next run
or a reboot clears `/tmp`.

## Nightly automation with cron

`opkg install cron` above installs Vixie cron with an init script that Entware's
boot process starts. Add a crontab entry in `/opt/etc/crontab` (root's):

```cron
30 4 * * * root /opt/bin/app-updates.sh --apply >/dev/null 2>&1
```

Start it once: `/opt/etc/init.d/S10cron start` (if the name differs, list
`/opt/etc/init.d/` for the exact script). Verify the next day that
`/opt/var/log/app-updates.log` shows the run.

## Run at boot instead (TV on a power switch)

If the TV's power is cut overnight, a scheduled nightly job never fires.
Trigger the updater once at every boot through Entware's init chain (the same
mechanism that auto-starts crond):

```sh
cat > /opt/etc/init.d/S99app-updates <<'INIT_EOF'
#!/opt/bin/bash
# Run the updater once at boot, after the network has settled.
[ "$1" = "start" ] && {
  ( /bin/sleep 120; /opt/bin/app-updates.sh --apply >/dev/null 2>&1 ) &
}
exit 0
INIT_EOF
chmod 755 /opt/etc/init.d/S99app-updates
```

The delay is deliberate: at boot, Entware services start before the network is
fully up, and an early run would just fail. Test without rebooting with
`/opt/etc/init.d/S99app-updates start`, then check the log. Keeping the
nightly crontab entry as well is harmless and covers days when the TV is
merely in standby at 04:30.

## Auto-enrolling new apps

Set `AUTO_ENROLL="yes"` in the config and every newly installed homebrew app
is added to the update whitelist automatically — no SSH needed after
installing something new. Tracked ids live in `/opt/etc/app-updates.enrolled`:

- a plain line (`com.example.app`) is enrolled and auto-updated
- to stop auto-updating an app, prefix its line with `!` in that file — it
  stays excluded as long as it is installed (deleting the line instead would
  re-enroll it on the next run)
- uninstalling an app removes its entry; a reinstall is treated as new and
  enrolled again
- Homebrew Channel and its Updater are never enrolled, regardless

`--check` reports new apps as "would be auto-enrolled" without changing
anything; `--apply` persists the enrollment and mentions it in the
notification.

## Gotify notifications

The script POSTs to the standard message endpoint:

```
{GOTIFY_URL}/message?token={GOTIFY_TOKEN}
```

with `{"title": ..., "message": ..., "priority": ...}` — priority 5 for
successful updates, 8 for failures. Create an application token in your Gotify
web UI and put it in the config. The config file holds the token, so it is
installed with mode 600; don't commit it anywhere.

## Notes and caveats

- The extra repositories you add inside Homebrew Channel's own UI are stored in
  its frontend localStorage, which is not readable from SSH. Any repo you want
  this script to check must be listed in the config explicitly (the two
  defaults cover everything in this setup).
- Apps update in place; app settings survive. If an app misbehaves after an
  unattended update, the toast/Gotify message and the log tell you exactly
  which app and version changed.
- Version comparison is numeric-segment based, same approach as HBC's
  `versionHigher`. Pre-release suffixes (e.g. "0.8.5 b2") compare numerically
  on their numeric parts.

## Troubleshooting

**Installs fail with `FAILED_IPKG_INSTALL` / "Failed to extract package" (errorCode -5).**
0.3.3 checks the common causes in order and logs which one stopped it:

- **Stale half-installed record.** A failed attempt can leave the package
  registered at the new version as `install ok half-installed` while the app
  directory still holds the old version. Every retry then fails. The script
  removes only that package's status stanza, after backing up the database to
  `/media/developer/apps/var/lib/opkg/status.before-app-updates`.
- **Not enough space.** The script computes the unpacked `data.tar.gz` size and
  compares it with free space on `/media/developer/apps`, plus `MIN_FREE_MB`.
  A rejection is logged as `not enough space`, and no install is attempted.
- **Epoch timestamps.** Some newly built ipks carry zeroed (1970-01-01)
  timestamps inside their tar archives, which webOS rejects as "implausibly
  old". The script repacks those with bare ar member names, mode `100644`, and
  fixed timestamps. It needs GNU tar and `ar`: `opkg install tar binutils`.
  Without them the original package is installed unchanged.

Check the per-package install transcript at
`/tmp/app-updates/install-<app-id>.log`, and the system log with
`grep -iE "appinstall|opkg|ipkg" /var/log/messages | tail -30`.

**A toast claims an update installed but the version never changed.**
Fixed in 0.3.3. The script waits for the terminal `state:"installed"` event and
then verifies `.version` in the app's `appinfo.json`. The install service often
closes the subscription with `returnValue:false` and
`"install has been disconnected."` after a successful install; that disconnect
is no longer treated as a failure.

## License

MIT — see [LICENSE](LICENSE). Copyright (c) 2026 Erik Ellsinger.
