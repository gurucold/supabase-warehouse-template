# Monitoring and Slack alerts

One small program, `scripts/watch.mjs` (the checker), watches an installation. A systemd timer runs it every 5 minutes.
It checks the host, the database, the containers, the gateway and the backups, and tells the facility's own Slack channel
when something is wrong. A second timer runs `watch.mjs daily` once a day: it makes and verifies a backup and applies
retention. The two are separate units, so a broken checker does not stop the backups and a long backup does not stop the
checks: while it runs, the host, disk and database checks go on, and only the checks that need the services the backup
stops wait ([below](#what-it-checks)). There are no dashboards, no metric history and no extra containers: Slack is the only way an alert leaves
the host, and the optional external heartbeat ([below](#external-heartbeat-the-dead-man-switch)) is how a dead checker is noticed.

## Install the timer

Installing a systemd unit needs root, which `setup.sh`, `start.sh` and `db:restore-host` never use. Like the tunnel
service and the USB backup drive, the operator runs one command, from the installation user's account:

```bash
sudo bash scripts/watch-timer.sh install --state "$WAREHOUSE_STATE_DIR"
```

`setup.sh` prints this command when it finishes, and `start.sh` prints it whenever the timer is missing. Run it again
after a move of the checkout, a change of Node.js, or to change the time of the daily pass (`--daily-at HH:MM`, the
host's local time; default 02:30). `bash scripts/watch-timer.sh status` shows whether it is installed;
`sudo bash scripts/watch-timer.sh uninstall --state "$WAREHOUSE_STATE_DIR"` removes it.

The command writes five unit files: `<project>-watch.service` and `.timer` (the 5-minute checks), `<project>-daily.service`
and `.timer` (the daily backup, below) and `<project>-stack.service` (boot, below). The units name the Node.js through a link,
`~/.local/opt/node-current`, that `install` points at the Node.js prefix it was given, not at a versioned directory. After a
Node.js upgrade, unpack the new version, run `sudo bash scripts/watch-timer.sh install --state "$WAREHOUSE_STATE_DIR" --node
<new prefix>/bin/node` (or only `ln -sfn <new prefix> ~/.local/opt/node-current`), then `node scripts/watch.mjs status`. If the
Node.js the units run is gone, `bash scripts/watch-timer.sh status` says `MISSING`, and `start.sh` and `setup.sh` print the same fix. `npm run doctor` warns when the daily timer is not active.

**An installation updated from before the daily timer existed keeps making its backup** from its old checker unit (the one that
sets `WAREHOUSE_WATCH_DAILY_AT`): that `run` makes the pass as it always did, so an update never leaves a gap in the backups.
It is the old design (a long backup holds the checks off, and there is no boot unit), so the checker raises `daily_timer_legacy`
at once, in Slack, `status`, `doctor` and the `start.sh` hint, with the command to run: the `install` above. That alert is never muted.
Installing while the old unit is running warns first: it may be in the middle of the backup, and the install re-reads the unit's
time limit.

The boot unit, `<project>-stack.service`, runs `compose up -d --no-build --no-recreate` for the default profile after
`docker.service` at every boot. Docker restarts a container that exited but not one that was stopped, and the daily backup
stops four services for a while: after a power cut inside that time they would stay stopped until someone ran `start.sh`.
The unit starts stopped containers and creates missing ones, and nothing more: it never recreates a container or builds an
image, so a checkout that was pulled but not yet set up is not applied by a reboot (that is `setup.sh`, with its preflights and
the operator lock; a missing image is a job for `setup.sh` or `db:restore-host`). It `Wants=` Docker rather than requiring it, so
restarting Docker (an `apt` upgrade of docker-ce) does not run it again, and the checker and daily units run after it
(`After=<project>-stack.service`), so at boot neither heals nor backs up against containers it is still starting. The unit is
enabled, not started, by `install` (so installing never changes what is running).

**`stop.sh` survives a reboot.** It writes `<state>/config/stopped-by-operator`; `start.sh`, `setup.sh` and `restore.sh` remove it
when they bring the stack up. While the file exists the boot unit does nothing (`ConditionPathExists=!`), the checker does not
self-heal, and `status`, `doctor` and the `start.sh` hint say "stopped by the operator; run start.sh". So a reboot in the middle
of a manual procedure (a Major PostgreSQL upgrade, a restore) does not start the stack on an empty or half-replaced
data directory. If you stop the containers some other way, create the file yourself (`touch "$WAREHOUSE_STATE_DIR/config/stopped-by-operator"`).

The timer runs without a Slack webhook too (`--alert-webhook-file off`): the checks still run and record their state,
and the daily backup and retention still run. Only the Slack posts are off. `npm run doctor` warns when the timer is
not installed or not active, when the checker has not run in the last 15 minutes (the age of
`config/watch-state.json`), and when no webhook is stored.

## What it checks

An alert fires after two failing runs in a row (10 minutes), except the event alerts marked "at once".

| Alert | Fires when |
| --- | --- |
| `cpu_high` | CPU use averaged since the previous run is above 80% |
| `memory_high` | Memory use is above 85% |
| `disk_root_low` | `/` has less than 20% free |
| `disk_vhdx_drive_low` | Only on a Windows host (Ubuntu in WSL2): the Windows drive that holds the virtual disk (`/mnt/c`, or `WAREHOUSE_VHDX_DRIVE`) has less than 20 GiB or less than 10% free. `/` cannot show it, because it has the virtual size of the disk. Free space on that drive: [OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#watch-the-windows-drive). When the drive cannot be read (not mounted, no answer in 10 seconds, not a Windows mount) the alert fires too, saying so: set `VHDX_DRIVE=<mount point>` in `config/compose.env` if the distro is on another drive |
| `disk_low:<path>` | Another ext4, xfs or btrfs filesystem has less than 10% free (Docker's own mounts and read-only mounts are skipped) |
| `postgres_down` | `pg_isready` fails inside the database container |
| `db_connections_high` | More than 80 client connections (the ceiling is 100) |
| `db_long_transaction` | The oldest open transaction is older than 300 s. While it stays open, the phones' copies receive no newer change (the sync feed waits for it, WH-297; nothing is lost), so it is also the alert for a delayed sync feed |
| `db_cache_hit_low` | The cache hit ratio of about the last hour is below 90%, twice in a row. Each time is judged once at least 10,000 blocks were read in it (a quiet night makes it longer). Not judged: the time in which the database was restarted, and while the backup or another operator command runs. If it stays: the data has outgrown the database's memory (`--db-memory`) |
| `db_lock_waiters` | 5 or more sessions are waiting for the stock lock (advisory lock 71040, which serializes GRN, dispatch and document-numbering work). Likely cause: one transaction holds the lock for a long time (a stuck request, a manual session left open in a transaction), so saves in the app are slow or time out. First action: look at the oldest transaction, `bash scripts/compose.sh exec -T db psql -X -U supabase_admin -d postgres -c "SELECT pid, now()-xact_start AS age, state, left(query,80) FROM pg_stat_activity WHERE xact_start IS NOT NULL ORDER BY xact_start LIMIT 5"`, and end the one that is stuck (`pg_terminate_backend(pid)`); `db_long_transaction` usually fires with it. Two failing runs fire it; it repeats every 4 hours |
| `db_dead_tuples_high` | More than 100,000 dead tuples (consider `VACUUM`) |
| `service_down:<name>` | A service of the default profile is not running, or is unhealthy, or has been "starting" for more than 4 minutes. The 5-minute checker does not judge a container whose health is "starting" within 4 minutes of its start (so a run right after a host restart does not alert), unless that container restarted in the last hour (a crash loop gets no grace); `health`, `doctor --local` and the daily gate always count "starting" as failing. The optional `supavisor`, `cups` and `sensor-bridge` only while their container exists (`supavisor` only after `pooler.sh on`); `service_down:gateway-lan` only while the LAN fallback is on (`COMPOSE_PROFILES` lists `lan`). A bridge that runs but delivers nothing (hubs moved to new addresses) is `sensors_stale` below, not this alert |
| `sensors_stale` | Only while the `sensors` capability is on. Readings do not reach the database: no hub row, a hub offline or silent, no reading newer than the limit (16 minutes by default; 3 x the larger of `SENSOR_BRIDGE_HEARTBEAT_SECONDS` and `_POLL_SECONDS`, plus one minute), or `SENSOR_BRIDGE_HUBS` set with no `sensor-bridge` container. The summary names each fault, for example "Sensors: hub 192.0.2.10 offline for 5 days" (a reading fault adds "(readings limit 16 minutes)"). A query that fails or times out is also this alert ("the sensor tables could not be read"), not `check_error`. Not judged for the first 16 minutes after the database or the bridge container started (readings need that long to arrive; a container that restarted in the last hour gets no such grace); during those minutes a standing alert is kept, not cleared. The same holds after a start of the gateway, the functions or REST, which take the readings in, and while the daily backup keeps them stopped (see "During the nightly run"). Not judged while PostgreSQL is down (`postgres_down` says that). A stopped or unhealthy bridge is also `service_down:sensor-bridge`. What to do: `node scripts/doctor.mjs --local` names the fault and the command to read the bridge log; usually a hub got a new address (`docs/SENSORS.md`, Troubleshooting; `docs/TROUBLESHOOTING.md`, "Sensors show no data") |
| `sensor_range:<sensor id>` | Only while the `sensors` capability is on. A sensor with temperature limits stayed outside them for 15 minutes (`WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES` in `config/compose.env`). The summary names the sensor, its location and the reading; the detail the limits and times. Fires at once, posts once, and clears (one recovery post) after 15 minutes back inside. An excursion that was over before a check could see it is posted once afterwards, under `[CLEARED]` (see "An excursion nobody was told of"). The times in this and the next alert are India time, whatever time zone the host is set to, written as in the temperature report: "Outside its limits since 23-12-2026 02:40 India time" |
| `sensor_silent:<sensor id>` | A sensor that has reported before sent no reading for 30 minutes (`WAREHOUSE_SENSOR_SILENT_MINUTES`) while its hub is online and posting. A hub that is down is `sensors_stale`'s alone, not one alert per sensor. Fires at once, posts once, clears when the sensor reports again. A sensor taken away is set inactive in the app |
| `sensor_dropped` | The sensor bridge log of the last 24 hours holds `event=readings_dropped` (a batch refused three times, readings older than 29 days, or more than 200,000 queued rows). Repeats every 24 hours while the log shows one; read only while `SENSOR_BRIDGE_HUBS` is set here (a bridge run as its own Compose project is not read) |
| `service_healed:<name>` | The checker started or restarted that service itself, or has done so 6 times in 24 hours and stopped (see "Self-healing"; at once; stays for an hour, or while it is stopped trying) |
| `container_oom:<name>` | A container was killed for lack of memory (at once; stays for an hour) |
| `container_restarts:<name>` | More than 3 restarts in the last hour. A restart of the whole stack (a host or WSL distro restart, or a start of the stack: every running container gets a new start time, all within 5 minutes of each other, and more than half of the default-profile services run) is not counted here but in `stack_restarts`; a container that starts late but within 5 minutes of the last recorded stack restart is part of it. One container or a subset restarting is counted, and a container's own restart counter always is |
| `stack_restarts` | The whole stack restarted more than 3 times in the last hour (the host, WSL or Docker keeps restarting); one alert for the stack, not one per container |
| `container_memory:<name>` | A container uses 90% or more of its memory limit |
| `api_down` | The gateway does not answer `get-public-config` on this host |
| `rest_down` | The REST service (PostgREST) does not answer through the gateway on this host: an anonymous `POST /rest/v1/rpc/get_public_config` with this installation's anon key is refused, times out (15 s) or gets a 5xx (two failing runs). Any other answer, a 4xx such as 429 included, means REST is up and does not raise it |
| `public_https_down` | The public HTTPS address does not answer, or answers as another installation |
| `lan_http_down` | The LAN fallback is on (`LAN_ENABLED=true`) and `http://<LAN address>:<port>/functions/v1/get-public-config` does not answer from this host, answers as another installation, or answers without `X-Warehouse-Path: lan`; or a REST request to `/rest/v1/` with this installation's anon key is refused by the LAN gateway's key check (HTTP 401: the container was not recreated after `rotate-keys.sh`) or does not reach the REST service (5xx); or phones are told that the network is encrypted and the LAN signer does not encrypt (run `bash scripts/lan.sh start`) (two failing runs; silent while the fallback is off; see "LAN fallback") |
| `lan_ip_changed` | The LAN fallback is on and the host no longer has the address `LAN_BIND_IP` (the router gave it another one): phones cannot reach the fallback and the `gateway-lan` service is not started; the public path is not affected. The checker moves the fallback to the new address by itself when it can tell which one it is (`lan_moved`, see "LAN fallback"); if this alert stays, run `bash scripts/lan.sh on auto` |
| `lan_moved` | The checker moved the LAN fallback to the host's new address (at once; held for an hour; see "LAN fallback"). Phones that use the internet learn the new address within minutes. Reserve the address in the router |
| `lan_follow_failed` | The checker could not move the LAN fallback to the host's new address, or could not start it once the address was there (at once; tried again at the next run, then after 10, 20 and at most 30 minutes; the earlier settings stay; the public path is not affected) |
| `lan_default_failed` | Setup or an upgrade could not turn the LAN fallback on by default (no usable private address, the port taken: the reason is in `config/lan-default-failed`), and it is still off. Cleared by `bash scripts/lan.sh on auto` (or `bash scripts/lan.sh off`, which keeps it off); `doctor` warns about it too |
| `api_error_rate_high` | More than 5% of the gateway's requests in the last 5 minutes were 5xx (judged from 10 requests up) |
| `api_latency_p95_high` | The gateway's p95 latency over the last 5 minutes is above 2 s (same minimum) |
| `api_429_rate_high` | More than 2% of the gateway's requests in the last 5 minutes (judged from 50 requests up), or more than 20 of them, were answered 429 (rate limit): a client, or every phone on one Wi-Fi, is being refused |
| `pdf_renderer_down` | The function runtime cannot reach the PDF renderer |
| `sms_delivery` | Checked every hour: more than 20% of the last 24 hours' sign-in code requests (judged from 10 requests up), or more than 10, or at least half of the last hour's (from 5 requests up), were not accepted by the SMS provider (at once; see "SMS delivery") |
| `sms_ceiling_reached` | The SMS spending ceiling is reached: this hour's SMS sends are at `otp_global_hourly_cap`, or the last 24 hours' SMS sends at `otp_daily_provider_attempt_cap`; code requests are refused until it frees up (at once, then once a day while it lasts) |
| `sms_unknown_share_hour` | Numbers the facility does not know have used up their share of this hour's sign-in SMS (`otp_unknown_hourly_cap` while it is below `otp_global_hourly_cap`, otherwise half of that). People the facility knows can still sign in; new people get no code until the hour passes (posted and repeated like `sms_ceiling_reached`; see "SMS delivery and the clock") |
| `sms_unknown_share_day` | The same for the last 24 hours: unknown numbers have used up half of `otp_daily_provider_attempt_cap` (never without a daily ceiling) |
| `break_glass_used` | A break-glass sign-in code (any worker's) was made or used in the last 24 hours (at once; see "Break-glass sign-in") |
| `audit_write_failed` | An audit row could not be written in the last 24 hours; the save went through (once a day while it lasts; see "audit_write_failed") |
| `clock_unsynced` | `timedatectl` says the clock is not synchronised, or the host clock is more than 10 s from the clock of the public address's Cloudflare edge |
| `cloudflared_old` | Weekly warning (it repeats every 7 days, not every 4 hours; it never calls the network). The installed `cloudflared --version` was released 11 months ago or more (Cloudflare supports only versions within a year of its newest, and the tunnel runs with `--no-autoupdate`); or the output of `cloudflared --version` is not one this check knows (a warning of its own, also weekly); or the tunnel's unit (`warehouse-<state directory name>-tunnel.service`, else the stock `cloudflared.service` where the first is not running) is running a binary that was replaced since it started (its `/proc/<pid>/exe` says `(deleted)`, or the file on disk is newer than the unit's start): restart it. Nothing is judged where `cloudflared` is not installed. Fix: `sudo apt install --only-upgrade cloudflared`, then `sudo systemctl restart` the tunnel unit ([Monthly host maintenance](OPERATOR_INSTALL.md#monthly-host-maintenance)) |
| `host_node_eol` | Weekly warning. The Node.js that runs the checker is within 60 days of the end of its major, or past it: 22 on 2027-04-30, 24 on 2028-04-30, 26 on 2029-04-30; a major outside the table warns too: an odd-numbered one (no long-term support), an older one, or one newer than the table (the table is `NODE_END_OF_LIFE` in `scripts/watch.mjs`, and the dates in [MAINTENANCE_CALENDAR.md](MAINTENANCE_CALENDAR.md)). Fix: unpack the next even-numbered major and run `sudo bash scripts/watch-timer.sh install --state <state> --node <path>` |
| `root_copy_stale` | Weekly warning. A file that was installed with `sudo` is not from this checkout: the USB backup helper (`/usr/local/libexec/warehouse-usb-backup`, a copy of `scripts/backup-usb.sh`), its udev rule and unit, or the checker, daily and boot units. Each of those files other than the helper carries `# Recipe: sha256:<hash of the script that wrote it>`; one without the line was written by an earlier release. Only what is installed for this state is judged. Fix: the alert names the command, `sudo bash scripts/watch-timer.sh install --state <state>` and/or `sudo bash scripts/backup-usb.sh setup --state <state>` |
| `central_key_file` | The central sign-in key file the configuration names is missing or unusable |
| `backup_missing` | No successful backup for 26 hours (or none yet, 26 hours after the first run); never muted |
| `backup_failed` | The last daily backup failed; never muted |
| `restore_space_low` | The free space in the state's `data/` is below the stored files of the newest verified backup, plus the size of its database dump, plus 1 GiB (on a Windows host also: the restore would leave the Windows drive that holds the virtual disk below 20 GiB): the in-place restore that is the way back from an upgrade (`scripts/restore.sh` refuses below the first and last of these; the dump is replayed into the new database) would not fit. A minimum: the photos added since and new images come on top. Judged every run, from the newest backup on `config/backups-verified.list` (its `storage_bytes=`, for a v5 backup the size of its tarball); nothing is judged until a backup has been verified; not judged while the daily pass holds the lock. **Repeats once a day**, not every 4 hours like the other alerts: it needs disk, not a quick fix. Free space or add disk ([Disk space](OPERATOR_INSTALL.md#disk-space)) |
| `offhost_copy_missing` | **Weekly** (repeats every 168 hours), **never muted**, and the "no copy yet" cases wait until the checker has run for 7 days (time to plug a drive in): the USB backup is not set up (the backups and the backup key then sit only on this one disk), or it is set up and has made no copy yet. The other cases are said at once: the USB copy is stale (its last good copy is 2 days old while the daily copy is on, 7 days with `--no-daily`) or failed; or it still writes readable archives although nobody typed `--no-encrypt` (the installation never reran `sudo bash scripts/backup-usb.sh setup --state <state>` after encryption became the default); or its archives are encrypted and the key copy is not confirmed (no `config/backup-key.escrow`, or one for another key: `bash scripts/backup-key-escrow.sh show`); the same rule as `npm run doctor`. The fix is `docs/OPERATOR_INSTALL.md`, "USB backup drive". A checked off-site upload from the last 2 days (the optional off-site copy) counts as the off-host copy. A facility that has decided not to keep an off-host copy records it, as the user that runs the checker, with `printf '%s\n' 'We have decided not to keep a copy of the backups outside this host.' > config/offhost-copy-declined && chmod 600 config/offhost-copy-declined` (a regular file, owned by that user, mode 0600, exactly that sentence: anything else is ignored); the "no copy" part of the alert then stays silent (a backup key copy that is not confirmed is still said) |
| `offsite_upload_failed` | Only when the optional off-site copy is on ([OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#off-site-copy-optional)). **Daily** while it lasts: the last upload failed, did not finish or did not check against the bucket (the message names the cause: credentials, bucket full, network, a changed object), or no upload has been checked for 2 days, or some files have not been read back for more than 30 days (the message says how many and what to do; the copy itself was sent). It never stops the local backup. A checked upload from the last 2 days also satisfies `offhost_copy_missing` (the key copy check stays) |
| `retention_failed` | The last retention clean-up failed |
| `daily_timer_legacy` | The checker unit is from before the daily timer: the backup still runs inside it (at once; never muted; see "Install the timer") |
| `upgrade_interrupted` | An upgrade did not finish: `config/upgrade-in-progress` exists and no command holds the operator lock, so `upgrade.sh` is not running (at once; **never muted**). The facility may be half upgraded and the API is closed to phones (maintenance mode) until a person finishes the upgrade (the same command again) or goes back; `node scripts/upgrade-record.mjs report` prints both, `bash scripts/maintenance.sh off` opens the API. Services are not restarted by the checker meanwhile (see "Self-healing"). An upgrade that stopped before its backup was proved changed nothing: the record says so. If the alert says the API is open, the upgrade had finished and opened it, and the health check after that failed: run `node scripts/watch.mjs health`. The same alert also fires, with the summary "Maintenance mode is on and nothing is running that owns it", when `config/maintenance` exists, no upgrade is recorded and no command holds the lock: a backup that was killed part way (it leaves `config/maintenance-owner` beside the marker) or a maintenance mode left on; `bash scripts/maintenance.sh off` opens the API. A killed backup's maintenance mode is opened by the checker itself when it can tell that backup is gone (see "Self-healing"); then the alert does not fire and one `[REOPENED]` message is posted instead. The alert says when the checker is waiting for the services, or that its attempt failed |
| `operator_lock_stuck` | A setup or restore (or any command but the daily pass) has held the operator lock for 2 hours or more; the daily pass, 4 hours or more; a copy to the USB drive, 6 hours or more; an `upgrade.sh` (while `config/upgrade-in-progress` exists), twice the time of the last backup plus the last verify, but not under 2 hours and not over a day |

While an operator command (setup, backup, restore, stop) holds the lock, the checker judges nothing: those commands stop
services on purpose. The daily pass is the exception, because it takes hours by design, and so is a copy to the USB drive (see "USB run and the checker"): while one of them holds the lock the checker keeps
running the checks that need none of the services the backup stops (`cpu`, `memory`, `disk`, the database, the backup files, the
break-glass check and the sensors: `sensor_range`, `sensor_silent` and `sensors_stale`) and posts their alerts, and leaves the service,
gateway and PDF checks and self-healing alone until it is over. The lock counts as stuck after 2 hours, or after 4 hours when the state says the daily pass is the one running
(the daily unit's own time limit; a pass the state still calls running after 4 hours is taken as cut short), or after 6 hours when it is a copy to the USB drive, or, while
`config/upgrade-in-progress` exists (`upgrade.sh` does a backup, the proof that it restores and the migrations under one lock), after twice
the time of the last backup plus the last verify, when that is more than 2 hours (never more than a day). The backup's time is
`duration_seconds=` in the newest backup's `metadata.txt`; the verify's is the third field of the newest line of `config/backups-verified.list`
that has one (`upgrade.sh` records it; the nightly pass does not, and then the backup's own time stands in). A stuck lock turns
every check, but not self-healing, back on.

**During the nightly run the cold rooms are watched as at any other hour.** The backup never stops the database, so the sensor checks run every
5 minutes from the start of the run to its end, the check of the backup, the clean-up and the off-site copy included. For its dump the backup
does stop the services that take the readings in (the gateway answers 503, the functions and REST are stopped). The sensor bridge keeps its
readings meanwhile and sends them when the services are back, at most about 10 minutes later. In that time:

- A room whose last reading was outside its limits is alerted after 15 minutes, as usual. The post names the time of that reading.
- What happened in a room after the last reading is not known until the readings arrive; the first check after that posts what is due.
- A sensor, a hub or the bridge that is quiet because of the stop is not reported as silent, and a standing sensor alert is not cleared for want
  of a reading. A sensor that had already been quiet for longer than the readings limit (16 minutes by default) when its hub last reported is
  reported as usual.
- This holds only while the backup that closed the API is alive (`config/maintenance-owner` names it) and, as after any start, until the readings
  limit has passed since the services were started again. The rest of the run is no excuse: when the backup could not start a service again, when
  the gateway, the functions or REST stop later in the run (the check of the backup, the clean-up, the off-site copy), or when the backup was
  killed, `sensors_stale` reports it while the run goes on, once no hub has been heard from for the readings limit.

**An excursion nobody was told of.** No check runs during a setup, a restore, an upgrade or a backup made by hand, nor while the checker is off or the
stack is stopped. An excursion of 15 minutes or more that began and ended in such a time is found by the first checks after it, as far as readings
were stored or arrive later from the bridge, and posted once under `[CLEARED]` as a "Past temperature alarm", with the sensor, its location, the highest (or lowest)
reading and the times. The same goes for one whose alert no channel accepted while it lasted. The checker finds them in the stretches the temperature
report lists and keeps in `config/watch-state.json` how far it has looked, per sensor, so each is posted once, also when a run started by hand overlaps the timer's; the time of the post is also recorded
on the stretch, which holds when that file is lost. At most 20 go into one message, the oldest first; the rest follow with the next runs. It is not
posted for a sensor that is muted or inactive then, or when it ended more than 31 days ago. The first run after an upgrade from a version without
this looks back to the last check before the upgrade (a day at most), so older ones are not posted.

**Which alert the temperature report shows at a time out of range.** The alert that was posted for it, also when it turns out longer or shorter, or to
have begun earlier, once more readings arrive. A later part of the same excursion (back inside for less than 15 minutes in between) is shown as covered
by that alert. Readings that arrive together after a stop do not hand the alert on to a later excursion: that one is posted by itself, as above
(one that a check sees while the earlier alert still stands goes on under that alert, without a post). "The alert
could not be posted" and "no alert channel set up" follow the same rule, and so does the alert of a silent sensor: a later time without readings does not take it
over. Before migration 322 every later stretch in such a delivery got the alert of the one that was still open. The upgrade takes these times away
where the posting time lies before the stretch began and the earlier excursion was surely over by then; where that cannot be told they stay. The report
then says "No alert was posted" there. Nothing old is posted because of it: an excursion that was over still counts as told
(`alert_state` 'posted' without `alert_posted_at` in `warehouse_security.sensor_stretches`).

The gateway rates (`api_error_rate_high`, `api_latency_p95_high`, `api_429_rate_high`) are read from the last 5000 lines of the gateway
log with their time stamps, cut to the last 5 minutes (`docker logs --since` is not used: on one Docker 29 host it returned nothing for
any window up to an hour). While the LAN fallback is on, the `gateway-lan` log (the same format) is read the same way and its requests
are counted in the same rates, so a phone that is refused on the warehouse network shows up here too.

### LAN fallback

The LAN alerts above are silent while `LAN_ENABLED` is not `true` (an alert left from before `bash scripts/lan.sh off` is cleared at the
next run), except `lan_default_failed`. `lan_ip_changed` is the usual one after a power cut: Docker cannot publish the container on an
address the host no longer has, so `scripts/compose.sh` leaves the `lan` profile out of the command (`start.sh` and the boot unit still
bring the public services up), `service_down:gateway-lan` is not raised (the service is not expected without the profile), and this alert
says what happened.

**The fallback follows the host's address.** At each 5-minute run, while the fallback is on, the checker runs `bash scripts/lan.sh follow`
when the host no longer has `LAN_BIND_IP`, has it but `gateway-lan` is not running, or has it back after a start that was put off without it:

- The router gave the host another address: the fallback moves to the new private address of the same interface (`config/lan-interface`,
  which `bash scripts/lan.sh on` records), with `bash scripts/lan.sh on <address>`. The port stays, and so does `LAN_CIDR` when the new address is
  inside it. So a move is done within about 7 minutes of the change (the next run plus the move). The move recreates the function runtime,
  which offers the new address to signed-in phones: the server pauses for a few seconds, and a save under way then ends as any lost answer
  does (the app never sends it twice). The move is the alert `lan_moved`. The checker never guesses: with no address on that interface yet
  it waits for the next run (the router may still be answering); with several, or for a fallback turned on before the interface was
  recorded and no single address of the host inside `LAN_CIDR`, it does nothing and `lan_ip_changed` stays. Only a private address is
  ever taken.
- The host has the address but `gateway-lan` is not running (after a power cut, the router answered after the boot unit had started the
  services): it is started.
- The host has its address back, and a setup, an upgrade or `bash scripts/lan.sh start` in between could not start the listener without it
  (`config/lan-start-pending` says so): it is started now. A `gateway-lan` that ran on meanwhile is replaced when it is of the earlier version
  or still answers 503 "upgrading", and left alone when nothing changed.
- A move or a start that fails leaves the earlier settings and raises `lan_follow_failed`; the checker tries again (next run, then after
  10, 20 and at most 30 minutes).

It does nothing while an operator command holds the lock, an upgrade is unfinished (`config/upgrade-in-progress`), the API is in
maintenance mode (`config/maintenance`) or the operator stopped the stack (`config/stopped-by-operator`), and nothing while the fallback is
off: `bash scripts/lan.sh off` is never undone by the checker. A server whose checker is not installed (`scripts/watch-timer.sh`) does
not follow: run `bash scripts/lan.sh on auto` there, and give the host a DHCP reservation either way. `lan_http_down` with the address still on the host means
the container is stopped or unhealthy (`bash scripts/lan.sh status`, `bash scripts/compose.sh --profile lan logs --tail 50 gateway-lan`),
or, when its text says the listener "refuses the anon key of this installation", that the container holds the keys from before a
`rotate-keys.sh` (the public-configuration probe has no key check and stays green, which is why the REST probe exists): recreate it with
`bash scripts/compose.sh --profile lan up -d --force-recreate --no-deps gateway-lan`. `service_down:gateway-lan` is an alert here, but
`doctor --local` (what `start.sh`, `setup.sh`, `upgrade.sh`, `restore.sh` and `rotate-keys.sh` end with) shows the same fault as a
warning only: a fault of the fallback never stops them.
See [TROUBLESHOOTING.md](TROUBLESHOOTING.md#the-app-says-the-lan-address-is-unreachable) and
[OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#lan-fallback-plain-http-on-the-warehouse-network).

## SMS delivery and the clock

`sms_delivery` reads `public.otp_verifications` every hour. Every code request ends as `accepted` (MSG91 took it) or `failed`
(MSG91 refused it: balance used up, DLT header or template rejected, wrong sender ID; or the request expired), and a request
that is still `sending` after 5 minutes never got an answer. All of those count as "not accepted"; requests younger than
5 minutes are left out. Two rules: more than 20% of the last 24 hours' requests (from 10 requests up) or more than 10 of them, and
at least half of the last hour's (from 5 requests up), so a balance that lapses during the Monday sign-in wave is told in the hour.
The alert fires at once (its next judgement is an hour away) and clears at the next hourly check. It sees
refusals and lost answers. It does **not** see a code MSG91 accepted and the telecom operator then dropped (a DLT suspension
after acceptance): that shows as users saying no code arrives, and the cure is in the MSG91 console
([TROUBLESHOOTING.md](TROUBLESHOOTING.md#sms-codes-not-arriving)). There is no balance check: MSG91's balance endpoint needs
a key with more rights than the sending key.

`audit_write_failed` is read every 5 minutes from `warehouse_security.audit_write_failures`, where the audit trigger records each audit row it
could not write (table, row id, action, error). The save itself is not stopped, so the audit trail has a gap for it; the alert repeats once a day
while there are failures in the last 24 hours. To look: `bash scripts/compose.sh exec -T db psql -X -U supabase_admin -d postgres -c "SELECT * FROM warehouse_security.audit_write_failures ORDER BY created_at DESC LIMIT 20"`.
Audit rows cannot be changed or deleted by any API role or the service role (migration 155); only the retention job removes them, after 8 years.

`sms_ceiling_reached` is read every 5 minutes from the counters that `operator_prepare_otp` keeps and posts once a day while a ceiling stays
reached (set them as OPERATOR_INSTALL.md, "SMS spending ceiling", says). It says the ceiling is reached, not how many people were turned away.

`sms_unknown_share_hour` and `sms_unknown_share_day` come from the same reading. Numbers the facility does not know get only a part of each
ceiling, and one of these alerts says that this part is used up, for the hour or for the last 24 hours. People the facility knows still get
their codes; only new people are refused. Like `sms_ceiling_reached`, each repeats once a day while it lasts and clears by itself. When the
whole ceiling of the same hour or 24 hours is reached too, only `sms_ceiling_reached` stands for it, and the share's alert is posted as
cleared. When the ceiling of the other one is reached, the text says that nobody gets a code for now. What to do:

- **Many new people are signing in today:** raise the ceilings (OPERATOR_INSTALL.md, "Before a day on which many new people sign in for the first time").
- **Nobody new is expected:** somebody is probably asking for codes for made-up numbers. Do not raise anything: the share is doing its work, and the
  rest is kept for your people. OPERATOR_INSTALL.md, "SMS spending ceiling", shows how to see where the requests come from.
- **A stored `otp_unknown_hourly_cap` of `0`** means that no unknown number ever gets a code, so `sms_unknown_share_hour` stays.

A database whose `operator_prepare_otp` is from before WH-728 has no such share, and neither alert is judged there.

`clock_unsynced` compares two things: systemd's own verdict (`timedatectl show -p NTPSynchronized`) and the difference between
the host clock and the clock of the facility's public address. The reference is the `ts=` line of `<public address>/cdn-cgi/trace`,
which the Cloudflare edge answers itself: the request never reaches the gateway (no log line, no rate-limit budget), and the
answer does not come from this host's clock. An address that is not behind Cloudflare has no such page; the check then uses the
`Date` header of an HTTPS `HEAD` to the function route, which the gateway may pass through from this host (it then shows a wrong
clock less well). Central sign-in
refuses a token when the host clock is more than 30 s off, so 10 s is the warning. When the public address does not answer,
only the first part is judged. Fix: `timedatectl set-ntp true`; if `NTPSynchronized` stays `no`, check that the host can reach
its time servers.

## Break-glass sign-in

`scripts/break-glass-admin.sh` (migration 126) prints a one-time sign-in code for a worker (administrator, supervisor or staff member; migration 132 widened it from administrators) while SMS does not work. Making
a code and signing in with one each write a row to `public.audit_log` (`table_name` `break_glass`, `action` `CODE_ISSUED` or
`SIGN_IN`; the code itself is never written). It is a way past the SMS code, so `break_glass_used` fires **at once** when such a
row is younger than 24 hours, and stays until the last one is a day old. The alert names the actions and the time of the latest
row, not the number. If it was you or your staff, nothing is wrong; if not, a person with shell access to the host did it: look
at `select created_at, action, user_id, ip_address from public.audit_log where table_name = 'break_glass' order by created_at desc`
(as `supabase_admin`, through `bash scripts/compose.sh exec db psql -U supabase_admin -d postgres`), end the sessions of that
worker, and change who has access to the host. A database without migration 126 has no such rows, so the check passes.

## Self-healing

Each run, while no operator command holds the lock, the checker looks at the services of the default profile:

- a service that is `exited`, or `created` (a power cut during `up`), is started again
  (`compose up -d --no-build --no-recreate --no-deps --pull never <service>`: that one container, nothing built, pulled or recreated,
  none of its dependencies touched);
- a service that is `unhealthy` for 3 runs in a row (15 minutes) is restarted (`compose restart <service>`), except the
  database: a database in crash recovery also reports unhealthy, and a restart only begins the recovery again.

At most once an hour per service and **at most 6 times in any 24 hours**: after that the checker stops, and `service_healed:<name>`
says "it needs a person" until the service is back (a service that never recovers is not restarted for ever). The action is
reported as the alert `service_healed:<name>`. Nothing is done to a
service whose `service_down:<name>` alert is muted: **mute before a planned stop of one service**, as before a `stop.sh`
(`stop.sh` removes the containers, which the checker never recreates). Nothing is done while `config/stopped-by-operator` exists
(see "Install the timer"). **Nothing at all is done while `config/upgrade-in-progress` exists** (`upgrade_interrupted`): a service started
or restarted then could be the new release's code on a schema that is only part migrated (the `functions` container reads its code when it
starts), and a person decides what the facility runs. The checker never recreates a container, so a
changed compose file or image is applied only by `setup.sh`. The optional `supavisor`, `cups` and `sensor-bridge` are left
alone.

**A backup killed while the API was closed.** The daily backup closes the API (maintenance mode) while it holds the services stopped, and
writes `config/maintenance-owner` ("backup <pid> <start time> <boot id>") beside the marker. If it is killed then (a power cut, out of memory,
SIGKILL), the checker runs `bash scripts/maintenance.sh off` itself, once, when **all** of these hold: the owner file names a backup (an upgrade,
a restore or a person's `maintenance.sh on` leaves none: `on` removes it); that backup is gone (the host booted since, or no `backup.sh` runs with
that pid); no upgrade is recorded; no command holds the operator lock; the host has been up for 15 minutes; and the database and the services
the backup stops are up. The 15 minutes let the services start at boot and the daily pass that the power cut made the timer miss start
(its timer is `Persistent`); a backup that is still running holds the lock and is never cut off. It then posts one `[REOPENED]` message: when,
the backup that was interrupted, and that it did not finish (the interrupted backup left only a `.warehouse-backup-staging.*` directory, which
is never a backup and which the next backup removes once it is 2 hours old, so `backup_missing` follows as for any missed night). In every
other case (no owner file, one that cannot be read or names something else, a backup that may still run, a failed attempt) the API stays
closed and `upgrade_interrupted` says so; open it with `bash scripts/maintenance.sh off` once nothing is meant to be running.

## How alerts behave

- An alert is posted once when it starts, again every 4 hours while it keeps firing, and once when it clears. New alerts
  of one run go out as one message.
- Once a day, after 09:00 local time, one "Monitoring is alive" message says how many alerts are firing. When the host restarted since the
  previous run (the kernel's boot id changed) it adds one line, "Host restarted at HH:MM." (with the date if it was on an earlier day), once;
  it is information, never an alert, and the first run after an upgrade only records the boot id. **A day
  without that message means monitoring is down**: the timer, the host or the webhook (revoked, channel deleted).
- If Slack does not accept a post, it is tried again at the next run; `status` shows the last failure.
- Nothing printed or posted carries a secret: passwords, tokens, database URLs and the webhook are replaced by `[REDACTED]`.

## The daily backup, verify, prune and retention

Once a day, inside the 6 hours after the chosen time, and only while the database and the services the backup stops
(`gateway`, `functions`, `rest`, `storage`) are up, `watch.mjs daily` runs `scripts/watch-daily.sh` under one operator lock (the optional off-site copy, its last step, gives it back as soon as it has chosen its backup, so that nothing waits for a long upload):
`scripts/backup.sh`, then `scripts/verify-restore.sh` on that backup, then it prunes older backups, then
`scripts/retention.sh apply`. **Pruning and retention do not wait for the backup or its verify**: they run after every attempt,
also when the backup was refused for lack of free space (the very night the disk needs them) or failed its verify. Only a
database that is not running or not healthy ends the pass before them (nothing was tried that day). The PDF renderer, a stopped or unhealthy `cups` or `sensor-bridge`, and a pooler that was stopped
on purpose do not hold the backup back; a pooler that runs but is unhealthy does (the backup restarts it and waits for it).
A pass that a power cut or a kill cut short is recognised at the next trigger (the operator lock is free while the state still
says "running"). When its backup was made and its verify had passed, the night has its backup: that result is recorded and no second
backup is made, which would close the app again. Otherwise, and in any doubt, the pass is made again at once. The same holds for a pass that
reached its own limit of 3 hours 45 minutes: the steps that ended keep their result, only the one that was running is reported as failed
(`retention_failed` for pruning and retention, `offsite_upload_failed` for the off-site copy) and is tried again the next night. The steps
before the off-site copy have limits that add up to 170 minutes, and the off-site copy gets what is left of the pass, 2 hours at most. The daily timer
fires at the chosen time and at each of the 5 hours after it: a trigger with nothing to do (the day is done, or the last
attempt was under an hour ago) exits at once, and a pass that failed or found the services down is tried again at the next
one. At most 3 times a day. Pruning keeps the newest 7 backup directories of this installation in `<state>/backups` (backups made
by hand there, with the same name pattern and instance, count towards the 7) and removes nothing if a backup is dated in
the future. **On top of the 7 it always keeps the newest backup that passed its verify**, however old, and never removes the one just
made. A backup counts as verified when `verify-restore.sh` passed on it: the pass then writes its name and the time to
`<state>/config/backups-verified.list` (one `name epoch` line per backup, with a third field, the seconds its verify took, when the writer knew it; mode 0600; the lines of backups that no longer exist
are dropped; `upgrade.sh` records the backup it takes and proves before an upgrade the same way, so that one counts as verified too). So a run of nights whose backup or verify fails cannot push the last good backup out of the 7, and a bad week
does not leave the disk with seven unchecked copies and nothing known to restore. **It also keeps the backup of an interrupted
`upgrade.sh`** (the one `config/upgrade-in-progress` names as the way back; the prune line says "kept ..., the backup of the
interrupted upgrade"), so the nightly backups cannot push it out while the upgrade waits to be finished or undone, **and the backup that is being
sent to the off-site bucket**, as long as that upload runs. **For 60 days it also
keeps the newest verified backup of each migration state** (the `migration_fingerprint=` line of the backup's `integrity.txt`: a new
fingerprint appears whenever a release applied a migration), the last copy from before each schema change, so that a defect found a
week or two after an upgrade can still be compared with the data as it was before it (the age is the backup's own date; the prune line
says "kept ..., the newest verified backup of an earlier migration state"). A backup that was never verified, or whose `integrity.txt`
has no fingerprint, is not kept for this. The photos of these backups are hard links to the photos of the other backups (never to the live files), so a kept
backup adds little beyond the files that changed since; the database dump of each is the cost ([Disk space](OPERATOR_INSTALL.md#disk-space)). The newest backup
verified within the last two days is also the one the next night's backup links its photos from; when none is that recent (nights
whose verify keeps failing), it links from the newest backup that passes its signature check instead, so the same new photos are not
copied again every night ([OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#backup-and-restore)). If nothing has been verified yet
(the list is empty until the first night that passes, for example right after an update to this release), the newest 7 are
kept, as before. When pruning is cut short, the backups that were never verified and are older than the newest verified one are
removed first; a backup that was half removed is finished at the next pass.
The daily status line (`node scripts/watch.mjs status`) shows what ran even on a night that failed: `Daily backup` carries the
failure, and when the verify failed it names the verified backup that is kept ("… verification failed (the newest verified backup,
warehouse-…, is kept): <reason>"); `Daily retention` says whether pruning and retention ran, how many old backups pruning removed and
anything else pruning had to say. A backup that went ahead with something to report carries it on a verified night's line: stored files
re-copied from a damaged earlier copy, or free space read with `stat -f` because `df` gave no number. A backup refused for
lack of space (or because the free space could not be read at all) is reported by `backup_failed` with the numbers
([TROUBLESHOOTING.md](TROUBLESHOOTING.md#backup-usb-drive-and-restore), "backup refused: not enough free space"). The USB
backup drive is separate: it keeps its own newest three archives ([OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#usb-backup-drive)).
The moment a night's backup passes its verify, the pass writes its name to `<state>/config/backup-nightly`: that is the backup the
daily copy puts on the USB drive, also when pruning, retention or the off-site copy fails afterwards.

### USB run and the checker

A USB backup run holds the operator lock from the moment it starts writing until it ends (it writes one archive and reads it back, checks
its restore, reads one of the older archives in full, and prunes). It is normally minutes; with 20 GB of photos and a USB 2.0 stick it can take
about an hour, and a slow stick longer. While the drive stays plugged in there is one every night, after the nightly pass, so the
5-minute checker **keeps the same checks going as during the pass**: the host, the database, the backup files and **the cold rooms**. The
service, gateway and PDF checks and self-healing wait until the copy is over. A copy stops no service, so a sensor or hub that goes quiet
during it is reported as at any other hour.

The run names itself in `<state>/config/usb-backup.running` while it holds the lock; the checker believes that only while the process is
alive. `operator_lock_stuck` fires when a copy has held the lock for **6 hours**, the unit's own limit, which ends a run that hangs.
A fresh backup that a drive attached by hand asks for comes before the copy and is judged as any other operator command.

## Mute and unmute

```bash
node scripts/watch.mjs mute 60                # silence every alert for 60 minutes (1 to 20160)
node scripts/watch.mjs mute 60 "service_down:rest"   # one alert only
node scripts/watch.mjs unmute                 # end all mutes
node scripts/watch.mjs unmute "service_down:rest"
```

**Mute before a planned `stop.sh`**: the checker keeps running while the services are stopped and reports each stopped
service as an alert. `stop.sh` says so when it finishes. The commands need `WAREHOUSE_STATE_DIR`.

**`backup_missing`, `backup_failed`, `offhost_copy_missing`, `daily_timer_legacy` and `upgrade_interrupted` are never muted.** A mute, whole or of one alert, covers every other alert; these
are posted anyway, and `mute 60 backup_missing` is refused. They are the only warning that the data is not being saved (or that no copy of it exists outside this host, or that
the backup hangs on an out-of-date unit, or that an upgrade stopped half way with the API closed to phones), and a
week-long mute while a service was being repaired must not hide it. The daily "Monitoring is alive" message says so whenever
a mute is active.

## Status and testing

```bash
node scripts/watch.mjs status          # what is firing, muted, the daily jobs and whether a pass is running, whether the API is closed (maintenance mode), the time zone, the last Slack failure
node scripts/watch.mjs run             # one pass of the checks now (what the 5-minute timer does)
node scripts/watch.mjs daily           # the daily pass, if the window is open and today's is not done (what the daily timer does)
node scripts/watch.mjs test-message    # post a test message to the facility's alert channel
node scripts/watch.mjs test-message sensors   # the same for the separate sensor-alert channel
node scripts/watch.mjs history [--days N]     # the local record of alert deliveries (default 30 days)
```

The window of `daily` is computed from `WAREHOUSE_WATCH_DAILY_AT`, which only the unit sets: to run the pass now with the installed
time, use `sudo systemctl start --no-block <project>-daily.service` and read it with `journalctl -u <project>-daily.service`.

`test-message` prints the HTTP status the channel answered and exits 0 only for a 2xx. Keep the evidence that a real message
arrived before relying on alerts.

## Alert delivery

Alerts leave the checker through one delivery layer (`scripts/notify.mjs`). The checker builds a channel-neutral message
(who it is for, the alerts and their state) and the layer sends it to every **target** of that audience. A target is one
configured channel; its id is stable (`facility-slack`, `sensors-slack`), and the checker state keeps each target's last
error and last heartbeat under that id (`delivery` in `config/watch-state.json`; state files from before the layer, with
`lastPostError`, `lastSensorPostError`, `lastHeartbeat` and `lastSensorHeartbeat`, are read and rewritten in the new shape
by the next run; for one release the file also keeps those old keys, mirrored from `delivery`, so a rollback or an older daily pass keeps the heartbeat timing and the errors). One target failing never blocks another. Delivery runs on this host, not in the database or a function,
because an alert has to go out exactly when those are down. The sign-in SMS is a separate path and is not touched.

**Slack is the only channel today.** Nothing about the options, the files or the message text changed with the layer.

**The local record.** Slack is the feed, not the record: its free plan hides messages older than 90 days. Every delivery
attempt (alerts, the daily heartbeat, test messages and the "cannot save its state" warning) is also appended to
`logs/alerts.jsonl` in the state: one JSON line with the time, the audience, the kind, the alerts (id, FIRING / STILL FIRING /
CLEARED, summary) and, per target id, whether it was delivered (HTTP status) or why not. A line never holds a webhook URL.
The file and its folder are private (0600 / 0700). It is kept 12 months and at about 2 MiB: when it gets larger, or its oldest
line is older than 12 months, the oldest lines are dropped (the file is rewritten through a temporary file and a rename).
It is not part of a backup, like the checker's other state (`watch-state.json`). If it cannot be written the checker warns once
per run and carries on: the record never stops a delivery. Read it with:

```bash
node scripts/watch.mjs history              # the last 30 days
node scripts/watch.mjs history --days 365
```

**Adding a channel later** (nothing of it exists yet): one adapter in `scripts/notify.mjs` (`label`, `validate`, `secrets`,
`render`, `send`), its own setup option and file next to `config/slack-webhook-url`, and one line in `loadTargets()` that turns
the file into a target with its own stable id. The checker, `status`, `history` and the doctor need no change.

### Slack

Each facility creates its own Slack **app** and enables its **Incoming Webhooks** (api.slack.com/apps, then Incoming Webhooks,
Add New Webhook to Workspace). Do not use a legacy incoming webhook (the old "Incoming WebHooks" custom integration) or a
Workflow Builder webhook: legacy webhooks are deprecated and Workflow Builder hooks need a different payload. Setup cannot tell
a legacy webhook URL from an app one (both are `https://hooks.slack.com/services/...`), so this is up to whoever creates it. The app counts
toward the free plan's limit on apps; one app can serve both channels (add one webhook for the facility channel and one for the
sensor channel to it). The free plan also hides messages older than 90 days, which is what the local record above is for.

Give the URL to whoever installs the facility. `setup.sh --operator` needs it:

- **On a terminal**, without `--alert-webhook-file`, setup asks for the URL (nothing is echoed; a URL that is not
  `https://hooks.slack.com/services/...` is refused, three tries), posts a test message **before anything is stored**,
  and stores the URL only after that. A rerun that already has a stored URL asks nothing.
- **`--alert-webhook-file ask`** forces the prompt on a rerun and replaces the stored URL.
- **`--alert-webhook-file PATH`** reads the URL from a private file (mode 0600, owned by the installing user, outside the
  checkout, one line). Create it without the URL entering the shell history: `install -m 600 /dev/null FILE` and an editor.
- **Without a terminal and without the option**, setup refuses.
- **`--alert-webhook-file off`** is for a non-production install: setup warns, removes any stored URL, and the checker
  records alerts without posting them. `npm run doctor` warns `No Slack webhook` on every run (no alert channel).

The URL is stored at `config/slack-webhook-url` in the state (mode 0600; never in git, a log, an environment variable or a
command line). The URL is not in a backup, so after `db:restore-host` run setup again to give it back (the sensor webhook below as well). It is a secret
that `rotate-keys.sh` does not change
([OPERATOR_INSTALL.md](OPERATOR_INSTALL.md#secrets-that-rotate-keys-does-not-change)).

### Separate webhook for sensor alerts

If Slack alerts are on (a facility webhook is stored) and sensors are on, a separate Slack webhook for sensor alerts is required.
Create a second incoming webhook for the channel the people who watch the cold rooms follow and give it to setup with
`--sensor-webhook-file PATH` (the same rules as `--alert-webhook-file`: a private file, mode 0600, outside the checkout, one
line; `off` removes it; leaving the option out keeps the stored one). It is stored at `config/sensor-webhook-url` (mode 0600), is
not in a backup, and `node scripts/watch.mjs test-message sensors` tests it.

- **Sent to the sensor webhook** (when it fires, repeats and clears): `sensors_stale`, `check_error:sensors_stale` (the sensor check could
  not run), `sensor_range:<sensor id>`, `sensor_silent:<sensor id>`, `sensor_dropped`, `service_down:sensor-bridge`, `container_restarts:sensor-bridge`, `container_oom:sensor-bridge` and
  `container_memory:sensor-bridge`. Every other alert stays on the facility webhook.
- **Heartbeat.** The daily "Monitoring is alive" message goes to the facility webhook as before and, when a sensor webhook is stored, also
  to the sensor webhook (a short "Monitoring is alive (sensor alerts)" message), so a silent sensor channel can be told from a broken one.
  Each webhook's heartbeat is tracked on its own: one failing does not block the other.
- **Fallback.** With no sensor webhook stored, the sensor alerts go to the facility webhook as before, so nothing is lost. The reverse never happens: facility alerts never go to the sensor channel, so `setup.sh` refuses `--sensor-webhook-file` when no facility webhook is stored or given in the same run (give `--alert-webhook-file` first), and refuses `--alert-webhook-file off` while a sensor webhook is stored unless `--sensor-webhook-file off` is given too.
- **Changing the routing while an alert is firing.** The checker records where an alert's start was sent; its repeats and its clear go
  to the same webhook, so the message that opened an alert in one channel is closed in that channel. Adding or removing the sensor
  webhook therefore takes effect for alerts that start afterwards; if the webhook an alert started on is removed, its later messages go to
  the other one.
- **Failed posts.** A failed post to the facility webhook is kept as `delivery["facility-slack"].lastError` in the checker state, a failed
  post to the sensor webhook separately as `delivery["sensors-slack"].lastError`; each is cleared only by a successful post to its own
  webhook. `node scripts/watch.mjs status` shows both, and `watch.mjs history` shows every attempt.
- **Doctor.** `node scripts/doctor.mjs` warns (never fails) when the facility webhook is stored, sensors are on and no sensor webhook is
  stored ("Sensors are on and Slack alerts are on, but no separate sensor webhook is set: sensor alerts go to the facility channel."), or the
  file does not hold a valid Slack webhook ("the sensor webhook file is not a valid Slack webhook"). It also warns when both files hold the same
  URL (the sensor webhook must be a separate webhook) and when the latest post to the sensor webhook failed within the last 24 hours
  (test it with `node scripts/watch.mjs test-message sensors`). Two different webhooks that post to the same Slack channel are not detected.
- **Notices.** `node scripts/set-capability.mjs sensors on` and the end of `setup.sh` print a notice (not an error; the exit code is
  unchanged) when a facility webhook is stored and no sensor webhook is.

## External heartbeat (the dead-man switch)

The checker cannot tell anyone that it has died. For that, give it the address of a dead-man switch: a service that expects
a ping every few minutes and alerts (by email, SMS or its own app) when the pings stop. healthchecks.io is one (create a
check with a 5 minute period and a 15 minute grace time, the schedule of the checker); any address that does this works. Put the https URL it gives you in
a private file (mode 0600, outside the checkout, one line) and give it to setup, which stores it as `config/heartbeat-url`:

```bash
bash setup.sh --operator ... --heartbeat-url-file /secure/warehouse-heartbeat-url.txt     # or: --heartbeat-url-file off (removes it)
```

(Writing `config/heartbeat-url` by hand, mode 0600, works the same.) `npm run doctor` warns while there is none. A facility that
decided against it records that, as the user that runs the checker, with `printf '%s\n' 'We have decided not to use an external heartbeat.' > config/heartbeat-declined && chmod 600 config/heartbeat-declined`
(a regular file, owned by that user, mode 0600, exactly that sentence: anything else is ignored), and the warning stops.

At the end of each successful 5-minute run the checker fetches that URL (a GET with a 5 second limit); it does so also when
an operator command holds the lock (the checker is alive then). A run that fails before it has saved its state sends no ping,
which is the point. If the ping itself fails, or the file is not mode 0600 and a single https URL, the reason is written to
the log (`journalctl -u <project>-watch.service`) and `node scripts/watch.mjs status` shows `External heartbeat: not sent`; it
is never an alert, because Slack may be what is down. The URL is a secret (anyone who knows it can fake the ping), is not in
backups, and has to be put back after `db:restore-host`. The daily "Monitoring is alive" Slack line stays: it covers a
checker that runs but cannot reach Slack the other way round.

## The support link

An optional, outward-only health report for the GCSA support desk, so that support sees a problem before the owner does. It is **off unless the
facility says yes**: setup asks on a terminal (Enter means no) and records the answer in `config/support-link-answer`; nothing is switched on
silently, and the facility's own Slack alerts and heartbeat do not depend on it. Nothing listens on the facility and no port is opened.

**How it works.** The support desk makes one check per facility on an outside heartbeat service (healthchecks.io or any service with a "success"
and a "fail" address and a readable last body) and gives the facility its address. After every 5-minute run the checker sends one `POST` to it:
the success address when all is well, the fail address (`<address>/fail`, or the second line of the file) when the state is `attention`. The send
has a 3 second limit, follows no redirect, never delays the run beyond that, and a failure is **never an alert at the facility**: it shows only
in `node scripts/watch.mjs status` ("Support link: on, not sent since ...") and the log. The address is a secret (whoever holds it can only send
reports, not read any), is stored as `config/support-link-url` (mode 0600) and is not in a backup.

```bash
bash setup.sh --operator ... --support-link-file /secure/support-link-url.txt    # one or two https lines: success address, optional fail address
bash setup.sh --operator ... --support-link-file ask                              # ask the question again
bash setup.sh --operator ... --support-link-file off                              # switch off
```

**What is sent** (JSON, `format` `warehouse-support-report-1`, at most 8 KiB, typically about 0.6 KiB; the receiving service keeps far more):

| Field | Meaning |
|---|---|
| `state` | `ok`, `attention`, `planned_stop` or `switched_off`; `note` says "switched off by the store" for the last one |
| `plannedStop` | `backup`, `upgrade` or `operator_command` while a command that stops services on purpose runs, else null (a copy to the USB drive stops none) |
| `instanceId`, `facility` | the server identity number and the facility's display name |
| `release`, `schemaHead` | the server release and database version |
| `reportedAt`, `hostRestartedSinceLastReport` | the time of the report; whether the machine restarted since the last good send |
| `lastBackupAt`, `lastVerifiedBackupAt`, `offBoxCopyAt` | times of the last backup, of the last backup proved by a restore check, and of the last good copy kept away from the machine (null: none, or not set up) |
| `diskFreePercent` | `system` (/) and `data` (the state's data directory), percent free |
| `openAlerts` | for each open alert its `kind` and `since`, nothing else (`service_down:gateway` is sent as `service_down`) |
| `alertChannelSet` | whether the facility's own Slack alert channel is set up |
| `minAppVersion` | the oldest app version this server accepts |

**Never sent:** customer, user or item names; any number or amount of receipts, dispatches, invoices, payments or stock; phone numbers; sensor names
or readings; the details of an alert; addresses on the facility's network.

**The state.** `attention` when any of these is open: `backup_missing`, `backup_failed`, `offhost_copy_missing`, `disk_root_low`, `disk_low`,
`disk_vhdx_drive_low`, `postgres_down`, `service_down`, `api_down`, `rest_down`, `public_https_down`, `upgrade_interrupted`, or the facility's alert channel is not
set up. Other alerts are listed and change nothing. While the nightly backup, an upgrade or another operator command holds the operator lock (or a live
backup owns maintenance mode), the services it stopped are left out of the report and the state is `planned_stop`, sent to the success address.
No report for 15 minutes is "silent" at the service: set its check to a 5 minute period and 15 minute grace.

**See it.** `node scripts/watch.mjs status` shows `Support link: on, last sent <time>` or `off`. `node scripts/watch.mjs support-report` prints the exact
report the next run would send (nothing is sent). `node scripts/watch.mjs support-log [--days N]` lists what was sent; the record is
`logs/support-link.jsonl`, kept 12 months (cut back about once a month, so up to 13) beside `logs/alerts.jsonl` (one line per send; the full body when it differs from the one before).

**Switch off.** `--support-link-file off` removes the address from use and records the answer; the next run sends one last report saying "switched off by the
store" (tried for a day) and from then on nothing is sent. The support desk then pauses that check and removes it after 30 days. A host that
is local-only (`--ingress local-only`) has no way out and no support link.

## A newer release

`node scripts/doctor.mjs --local` prints `Note: vX.Y.Z is available (this facility runs vA.B.C)`, and the daily "Monitoring is alive" message
carries `Release: ...` with the same words, when the origin holds a newer final release tag (release candidates are ignored). The lookup runs
once per day for the message. When the running line has a newer release of its own that is not the newest overall, the line names it first
(`v0.6.3 is available for your line (this facility runs v0.6.2); newest is v0.7.1`). It adds ` \u2014 Security release` when any newer final
release has "Security" in its GitHub title ([SECURITY.md](../SECURITY.md)), and `; support for the vA.B line ends YYYY-MM-DD` (or `ended`)
when the running line is behind, from the publication dates of the next two minor releases (GitHub, else tags this checkout already holds).
It is information only: never an alert, never a Slack message of its own, and a lookup that fails (no network, GitHub unreachable) leaves
the line out.

**What leaves the host.** The lookup contacts GitHub without any account or token: `git ls-remote --tags origin` and one request to the
public releases list of the origin (`api.github.com/repos/<owner>/<repo>/releases`, only when the origin is on github.com). GitHub therefore
sees the facility's public IP address and the checkout's own repository name; no business data, no instance name and no credential is sent.
Both calls have a 10 second limit, follow no redirects, and never prompt. A host that must not contact GitHub from the facility simply gets no line.

## An association view with healthchecks

(The support desk's richer view, with health signals in the ping body, is [The support link](#the-support-link); this section describes the plain up-or-down board.)

An association that wants to see which of its member facilities have gone quiet can own one healthchecks.io project (or a
self-hosted healthchecks) for the purpose:

- one **project**, owned by the association, with one **check per facility**, named by the facility (its company name);
- each check's schedule matches the checker: a **period of 5 minutes** and a **grace time of about 15 minutes** (the checker pings at the
  end of every 5-minute run, so three missed runs make a check late and then down);
- the check's **ping URL** is given to that facility's operator, who gives it to setup as `--heartbeat-url-file` (above). The URL is a secret
  of the facility and of the association: send it privately, and replace it (a new check, or a reset URL) if it leaks.

The board then shows each facility as **up**, **late** or **down**, and when it last pinged. The ping is an empty GET
request to that URL with no business data, no names, no counts and no alerts; the association's service sees the facility's public IP address and
the times of the pings, and the check's name is chosen by whoever creates it. The facility's own Slack alerts are not copied
to the association. The checker pings one address, so the association's check is that facility's dead-man switch; a facility that prefers its own (or both) can keep its own check and give the association a second one only by running a second pinger, which this repository does not provide.

## Finding a slow query

The database logs every statement slower than 1 second (and every temporary file of 10 MB or more), with its text and no
parameter values; connections are not logged. The log is the `db` container's, 3 x 10 MB, and starts empty when the container is
recreated. To see the slow ones of the last day, newest last:

```bash
bash scripts/compose.sh logs --since 24h db | grep -A2 'duration:'
```

A line reads `duration: 1523.419 ms  execute <unnamed>: SELECT ... WHERE id = $1`. `$1` stays `$1` on purpose (a value could be a
sign-in code). The same statements, summed, are in `pg_stat_statements` (`bash scripts/compose.sh exec db psql -U supabase_admin -d
postgres -c "SELECT calls, round(total_exec_time) AS ms, left(query, 80) FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 10"`).
The API roles are cut off by the database itself: `anon` after
3 seconds, `authenticated` after 8 (an answer with `canceling statement due to statement timeout`; [CONTAINER_SECURITY.md](CONTAINER_SECURITY.md#database-roles)).

## Finding one request

Every answer of the gateway carries an `X-Request-Id` header: 32 random hexadecimal characters, made by the gateway for that request
(a value the client sent is replaced). It is also the last field of the gateway's access line, and the gateway passes it to PostgREST,
Storage and the functions. To follow one request that failed on a phone, take the id from the app's report or from the response
(browser tools show response headers), then search the logs for it:

```bash
ID=0123456789abcdef0123456789abcdef   # the id from the phone or the response
bash scripts/compose.sh logs --since 48h gateway | grep "$ID"
bash scripts/compose.sh logs --since 48h functions | grep "$ID"
```

The gateway line gives the time, path, status and duration; the functions log writes `request_id=<id>` on its server-side error lines
(the profile lookup and the PDF renderer among them). The id carries no user data, so it is safe to paste into a message. The gateway keeps ten
10 MB log files, and a recreated container starts with an empty log; before an upgrade, a key rotation or a database password rotation the
last 48 hours of the log of each of `gateway`, `gateway-lan`, `functions`, `rest` and `supavisor` are saved, redacted, in `$WAREHOUSE_STATE_DIR/diagnostics/pre-<label>-<utc>/` (the newest five stay), so
search there too when the request is older than the restart. By hand: `node scripts/service-diagnostics.mjs save <label>`. The printed way back of an interrupted upgrade starts with the same command (`save rollback`).

## What it does not cover

There is no metric history and no dashboard: the checker keeps only its state (`config/watch-state.json`,
`config/watch-mutes.json`) and the last backup and retention results (`config/watch-backup.last`,
`config/watch-retention.last`). Not covered: the Cloudflare tunnel process (the public-address check sees its effect),
certificate expiry, a code the SMS provider accepted but never delivered, application errors. Email and paging are not supported by this repository.
