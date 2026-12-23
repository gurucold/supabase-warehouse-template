# Tapo temperature and humidity sensors

Sensor readings reach this backend through a small bridge container that polls
the facility's Tapo hubs on the local network and posts what it sees to the
`ingest-sensor-readings` function. The app reads the result from the database
(`sensor_status`, history RPCs) and re-reads it on a timer
(`sensor_latest`; there is no live push). The `sensors` capability in the public manifest is off by
default; the app shows the Sensors screen only where it is on.

**Sensors are optional.** An installation with no sensors skips this whole document: nothing here is needed, the install is
complete without it, and the app simply does not show the Sensors screen. **If you do provide sensor details** (hub
addresses, the Tapo login, an ingest key), the install is not finished until you have verified in the database that
readings arrive: step 6 of [Run it as a profile of the installation](#run-it-as-a-profile-of-the-installation) is a
must-pass check, not a suggestion.

Built and tested without hardware so far: the bridge's unit tests, the image
check (`npm run test:sensors`), the function's handler tests and the database
tests (`tests/sensor_ingest.sql`). A run against real hubs, the heartbeat
interval against real T310 reporting and the app's timed re-read on a staff phone are
recorded separately before anyone is told the screen works.

## The hardware

- **Hubs:** Tapo H200 (the H100 belongs to the same device family). The sensors
  are children of a hub; the bridge never talks to a sensor directly.
- **Sensors:** Tapo T310 (temperature and humidity). A sensor reports to its hub
  on its own schedule; the hub keeps the latest values, battery-low flag,
  signal level and report interval of each child.
- **Login:** the hub accepts the Tapo account (e-mail and password) it was set
  up with, checked locally (python-kasa: `SmartTapoHub` family, AES transport,
  login version 3, HTTPS). No Tapo cloud call is made.
- **No reading time:** the hub exposes the current values but not when the
  sensor reported them. `measured_at` is therefore the time **the bridge
  observed** a value (UTC), not the sensor's own time.
- Each sensor is identified by its hub child id (`external_id`, 40 hex
  characters), each hub by its device id (`hub_id`). Names are set from the hub
  on the first reading only; a rename in this backend survives later readings.

## How a reading travels

```
 T310 ──▶ H200 hub ◀── poll every 5 min ─ sensor-bridge ── post every 60 s ──▶ gateway ──▶ ingest-sensor-readings
                                          (queue in /data)                          │ service key
                                                                                    ▼
                         sensor_readings (history) ◀── record_sensor_batch ──▶ sensor_latest ◀── app re-reads
                                                                          └──▶ sensor_hubs
```

- **Sampled every 5 minutes.** The bridge polls each hub every 5 minutes
  (`SENSOR_BRIDGE_POLL_SECONDS=300`) and queues a reading when a value changes,
  the battery flag flips, or 5 minutes (`SENSOR_BRIDGE_HEARTBEAT_SECONDS=300`)
  have passed since the last one for that sensor. With both at 300 every poll
  queues one reading per sensor, a change or a heartbeat, so each sensor has
  one row per 5 minutes (about 288 a day, about 26,000 in the 90 days kept). A
  heartbeat carries the unchanged values (`kind: "heartbeat"`) and is stored as
  a reading. Polls are about 5 minutes apart, not on the clock's 5-minute
  marks. Its change detector is stored in the volume, so a restart sends
  nothing new until the next sample falls due.
- **Stale.** A sensor is stale when `last_seen_at` is older than its
  `staleness_threshold_minutes`: 30 minutes by default, about six missed
  5-minute samples, so a restart or a failed poll or two does not flag it.
  `sensor_status` computes `stale` and `values_stale` at read time; nothing is
  written when a sensor goes quiet, so the app recomputes it from the clock.
- **Temperature limits.** An administrator sets a lowest and a highest temperature
  per sensor (`update_sensor_device`, parameters `p_temperature_min`,
  `p_temperature_max`, written only when `p_set_temperature_limits` is true; stored in
  `sensor_devices.alert_config`). `sensor_status`, `get_sensor_device` and
  `get_sensor_polling_data` then carry `temperature_alert`: `HIGH` above the highest,
  `LOW` below the lowest, null otherwise. No flag while the hub is offline or the
  temperature (`temperature_at`) is older than the sensor's staleness threshold.
- **Alerts (Slack).** The 5-minute checker (`scripts/watch.mjs`) posts to the sensor alert channel (the facility's channel when no sensor
  webhook is stored): `sensor_range:<sensor>` when a sensor with limits stays outside them for **15 minutes** (it names the sensor, its
  location, the reading, the limit and the time, in India time as in the temperature report; one recovery post when it has been back inside
  for 15 minutes; an excursion that was over before a check could run is posted once afterwards), and
  `sensor_silent:<sensor>` when a sensor that has reported before sends no reading for **30 minutes** while its hub is online (one
  recovery post when it reports again). A sensor with no limits gets only the silence alert. A hub that is down keeps the existing
  `sensors_stale` alert, not one per sensor; a sensor that was taken away is set inactive in the app so it stops alerting. Both times
  are facility settings in `config/compose.env`: `WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES` (default 15) and
  `WAREHOUSE_SENSOR_SILENT_MINUTES` (default 30), whole minutes from 1 to 1440. Only temperature limits exist today, so there is no
  humidity alert; SMS or call alerts wait for the alert-channel work. The checks also run during the nightly backup: MONITORING.md,
  "What it checks". The alerts are not tested against a real sensor yet.
- **Hub offline.** After three failed polls of a hub (about 10 minutes with the
  5-minute poll) the bridge sends heartbeats
  with `online=false` for it and keeps reconnecting with backoff; the app shows
  its sensors as OFFLINE.
- **Delivery.** Readings wait in an SQLite queue (`/data/bridge.sqlite3` in the
  `sensor-bridge-data` volume) until the function accepts them. A network
  error or a 5xx is retried with backoff from 15 seconds to 10 minutes; a 401
  pauses posting for 5 minutes; any other 4xx is dropped after three tries. **What is dropped:** a batch the server refused three times,
  readings older than 29 days, and the oldest readings beyond 200,000 queued rows. Each drop is logged as
  `event=readings_dropped reason=<refused_three_times|older_than_29_days|queue_over_200000_rows> hub=<id> dropped=<n>`, and the checker
  posts the alert `sensor_dropped` once a day while the last 24 hours of the bridge log hold one (a bridge run as its own Compose project is
  not read by the checker: read its own log).
  Sending a batch twice is harmless: `(device_id, measured_at)` is unique.
  Duplicates appear only when the bridge re-sends a batch whose answer it did
  not get (a timeout or a lost 200); a bridge that runs normally reports
  `duplicates=0`.
- **Retention.** `sensor_readings` older than 90 days (3 months) are removed by the database retention job (key
  `sensor_readings`, `npm run retention:preview`, deleted at the next
  `retention:apply`).
- **Hourly summary, kept 24 months (migration 136).** Before the raw readings go, the same job summarizes them in
  `sensor_hourly`: one row per device and **UTC hour** with the number of readings (`n`) and the minimum, maximum and
  average of temperature and humidity (a value no reading of the hour carries is NULL). Only completed hours are rolled up.
  The bridge may deliver a reading up to 30 days late, so every run rolls up again the hours of the last 31 days of a device
  that is already rolled up (a larger count replaces a stored one, a smaller never does), and a late reading is folded in.
  A run rolls at most 2,000 hours that have readings, and the raw readings are deleted only up to the hour already
  summarized for that device, so a first run on a long backlog loses nothing (the rest follows on the next days). Rows older
  than the `sensor_hourly` policy (730 days, 24 months) are removed by the same job, after the raw readings.
  `retention:preview` reports `sensor_hourly_rolled` (device-hours it would write; one device-hour is one row of one device
  and one hour) and `sensor_hourly` (summary rows it would delete) next to `sensor_readings`, and writes nothing. The table has
  no app-role grant; staff read it with `get_sensor_hourly(p_device_id, p_from, p_to)`, or one row a day or week with `p_bucket` (migration 304,
  [API_CONTRACT.md](API_CONTRACT.md)).
- **A silent or out-of-range time longer than 90 days stays whole (migration 304).** Before raw readings are removed, the job keeps
  per sensor what they leave open (the last reading, and a too-warm or too-cold time with its start, worst reading and count), so the
  temperature report still shows the true start. A gap that an earlier version had lost is put back by the migration from the hourly
  rows, in whole hours; the start of a too-warm or too-cold time that was shortened before the upgrade is not.

### What the app shows for each period

The sensor page ("Sensors", then a sensor) has period chips and an "Export CSV" button. Each reads from one source (app code:
`src/features/sensors/sensorHourly.ts`, `src/services/sensor-history-service.ts`, `src/services/sensor-hourly-service.ts`):

| Chip | Source | One chart point is | "Based on N readings" |
|---|---|---|---|
| "7 days" | `get_sensor_history`, raw readings | 1 hour | readings behind the period |
| "14 days" | `get_sensor_history`, raw readings | 2 hours | readings behind the period |
| "30 days" | `get_sensor_history`, raw readings | 4 hours | readings behind the period |
| "90 days" | `get_sensor_history`, raw readings | 1 day | readings behind the period |
| "6 months" | `get_sensor_hourly`, hourly rows | 1 day | sum of the hours' reading counts |
| "1 year" | `get_sensor_hourly`; a server without migration 136 gives `get_sensor_history` (weekly, raw) | 1 week | same |
| "2 years" | `get_sensor_hourly` (not offered by a server without migration 136) | 1 week | same |

- The 6 months to 2 years charts and their summary figures (average weighted by each hour's reading count, lowest and highest
  of all hours) come only from hourly rows; they have no raw readings, so a day older than 90 days is the lowest, highest and
  average of its hourly rows, with no individual reading behind it. A range longer than 400 days is asked for in several calls.
- **Export CSV** always reads the hourly rows (`get_sensor_hourly`) for the chosen chip, whatever its length: one line per UTC
  hour with readings (`device,hour_utc,count,temp_min,temp_max,temp_avg,humidity_min,humidity_max,humidity_avg`), made on the
  phone and shared. It is hidden when the server has no hourly summary, and answers "Nothing to export" when the range has no
  hourly row. It is not a dump of raw readings, also for the last 90 days.
- The hourly rows are written by the daily retention job and only for completed hours, so the newest hours (since the last run,
  up to about a day) are not in the 6 months to 2 years charts or in the CSV yet, while the 7 to 90 day charts have them. On a
  device with a long backlog the first runs roll at most 2,000 hours each, so older hours can appear over several days.
- The app offers a chip only when the sensor's data covers it, measured from the sensor's first reading
  (`first_reading_at`, `earliest_reading_at`). Both are the oldest row of `sensor_readings`, which keeps 90 days, so once a sensor
  has been running longer than that the oldest reading is about 90 days old and the "6 months", "1 year" and "2 years" chips are
  not offered, although the hourly summary holds them. (Read from the code, not yet seen on a facility.)

## The ingest contract

`POST /functions/v1/ingest-sensor-readings` with
`Authorization: Bearer <ingest key>` (64 hex characters; not a Supabase JWT,
and no `apikey` header is needed). Body at most 256 KiB and 500 readings:

```json
{
  "bridge": { "id": "sensor-bridge", "version": "1.0.0" },
  "hub": { "id": "<hub device id>", "host": "192.0.2.74", "online": true, "firmware": "1.2.3" },
  "readings": [
    { "external_id": "<40 hex>", "name": "TH2", "model": "T310", "kind": "change",
      "temperature": 3.4, "humidity": 61, "measured_at": "2026-10-13T08:15:30Z",
      "battery_low": false, "battery_percent": null, "signal_level": 3, "report_interval_s": 16 }
  ]
}
```

`temperature` (-50 to 80 °C) and `humidity` (0 to 100 %) may each be null, not
both; a value that is null keeps the previous value and its age in
`sensor_latest` (`temperature_at`, `humidity_at`). `kind` is `change` or
`heartbeat`. `measured_at` must lie
within the last 30 days and at most 5 minutes ahead. A reading out of range is
counted in `rejected` and the rest of the batch is stored.

| Answer | When |
| --- | --- |
| 200 `{ success: true, accepted, duplicates, rejected, devices }` | the batch was read; each reading is accepted, a duplicate, or rejected with a reason |
| 400 `Invalid request` | not JSON, too large, more than 500 readings, or a malformed hub |
| 401 `Unauthorized` | no bearer, not 64 hex (no database call is made), or a wrong or revoked key |
| 405 | any method but POST |
| 503 `Ingestion unavailable` | the function or the database cannot take the batch now (retry) |

Every answer carries `Cache-Control: no-store`; the key is never logged or
echoed. The gateway limits the functions route to 100 requests a minute per
client address; one bridge posts once a minute per hub.

## Ingest keys

A key belongs to one bridge and opens nothing but this function: the database
stores its SHA-256 only (`warehouse_security.sensor_ingest_keys`, readable by
no API role). Mint one on the installation, as the installation user:

```bash
cd /path/to/installed/backend
export WAREHOUSE_STATE_DIR=/absolute/path/to/this/warehouse
bash scripts/compose.sh exec -T db psql -X -qAt -v ON_ERROR_STOP=1 -U supabase_admin -d postgres \
  -v label=main-bridge < scripts/sensor-ingest-key.sql
```

The script is read from standard input (`-f` would look for it inside the
database container). `label` names the bridge (1 to 64 letters, digits,
spaces, dots, underscores or hyphens) and is required. It prints the key
**once**, as the only line of output. Put it straight into `SENSOR_INGEST_KEY` (below);
do not paste it into a chat, a ticket or a shared document. To mint a key and put it into `compose.env` without it ever
being shown, run this instead of the command above (it needs the line `SENSOR_INGEST_KEY=` in the file, which setup
writes; it writes nothing unless the output is a 64-character hex key, and the file stays mode 0600):

```bash
ENV_FILE="$WAREHOUSE_STATE_DIR/config/compose.env"
if grep -q '^SENSOR_INGEST_KEY=' "$ENV_FILE"; then
  KEY=$(bash scripts/compose.sh exec -T db psql -X -qAt -v ON_ERROR_STOP=1 -U supabase_admin -d postgres \
    -v label=main-bridge < scripts/sensor-ingest-key.sql)
  if [[ "$KEY" =~ ^[0-9a-f]{64}$ ]]; then
    sed -i "s/^SENSOR_INGEST_KEY=.*/SENSOR_INGEST_KEY=$KEY/" "$ENV_FILE" && chmod 600 "$ENV_FILE" && echo "key written"
  else
    echo "no key written: check the output of the mint command" >&2
  fi
  unset KEY
else
  echo "no key minted: $ENV_FILE has no SENSOR_INGEST_KEY= line" >&2
fi
```

If the line already held a key, that key stays valid: revoke it by its label (below).

To revoke a key
(the bridge then gets 401 and pauses), and to see which keys exist:

```bash
bash scripts/compose.sh exec -T db psql -X -q -v ON_ERROR_STOP=1 -U supabase_admin -d postgres \
  -c "UPDATE warehouse_security.sensor_ingest_keys SET revoked_at = now() WHERE label = 'main-bridge' AND revoked_at IS NULL"
bash scripts/compose.sh exec -T db psql -X -q -v ON_ERROR_STOP=1 -U supabase_admin -d postgres \
  -c "SELECT label, created_at, last_used_at, revoked_at FROM warehouse_security.sensor_ingest_keys ORDER BY created_at"
```

To replace a key: mint a new one under a new label (`main-bridge-2`; the
UPDATE above revokes every key of a label), put it in the bridge's
configuration, recreate the bridge, then revoke the old label.

## Run it as a profile of the installation

The bridge is the optional Compose service `sensor-bridge` (profile `sensors`,
image `<project>-sensor-bridge` built from `docker/sensor-bridge/`). It is on
the `default` network only: it calls the gateway at
`http://gateway:8000/functions/v1/ingest-sensor-readings` and cannot reach the
database. It needs the hubs' LAN addresses to be
reachable from the host (on a Windows host, see
[Sensors (Windows)](OPERATOR_INSTALL.md#sensors-windows)). `setup.sh` and `start.sh` start the core services
only; once a bridge container exists they replace it when its image or
configuration changed, and `stop.sh` stops it with everything else.

1. **Mint a key** (above; the second form writes it into `compose.env` for you, which makes the `SENSOR_INGEST_KEY` line of step 2 done). Also give each hub a DHCP reservation ([Keep the hub addresses fixed](#keep-the-hub-addresses-fixed)).
2. **Configure.** Set these lines in `$WAREHOUSE_STATE_DIR/config/compose.env`
   (setup writes them empty). Keep the file mode 0600.

   | Variable | Value |
   | --- | --- |
   | `SENSOR_BRIDGE_HUBS` | hub addresses, comma-separated: `192.0.2.74,192.0.2.79` |
   | `TAPO_USERNAME`, `TAPO_PASSWORD` | the Tapo account the hubs were set up with |
   | `SENSOR_INGEST_KEY` | the key from step 1 |
   | `SENSOR_BRIDGE_ID` | optional name shown in `sensor_hubs.bridge_id` (default `sensor-bridge`) |
   | `SENSOR_BRIDGE_POLL_SECONDS`, `_HEARTBEAT_SECONDS`, `_MAX_BATCH`, `_LOG_LEVEL` | optional: 300, 300, 200, INFO (poll and heartbeat 300: sampled every 5 minutes) |
   | `SENSOR_BRIDGE_SCAN`, `SENSOR_BRIDGE_RELOCATE_SECONDS` | optional: where to look for a hub that moved to another address (private CIDR networks of /22 or smaller, or `off`; default the /24 of each hub address) and how often at most (600 seconds); see "Keep the hub addresses fixed" below |
   | `SENSOR_BRIDGE_REBOOT_CRON` | optional five-field cron in UTC for a hub reboot, e.g. `30 21 * * 6` (Saturday 21:30 UTC, Sunday 03:00 IST); empty = never. Done once, with the first poll after the planned minute, or up to 6 hours later when the hub cannot be reached then |

   Compose reads this file with variable substitution: a password that
   contains `$`, a quote, or a space followed by `#` goes in single quotes
   (`TAPO_PASSWORD='p$ss#word'`), which Compose takes literally.
3. **Look before posting.** `--dump` connects to every hub and prints what it
   reports (ids, values, battery, report interval; no secret), storing and
   sending nothing (`--once --dump` is the same as `--dump`); `--once` polls
   and posts once, and a second `--once` straight after it posts nothing,
   because the change detector already holds every value. **Exit code:** `--check-config` reads no hub: it exits 0 when the settings are valid and 78 when one is wrong. `--dump` and `--once` exit 1 when at least one hub failed (`{"host": ..., "error": ...}` in the `--dump` output; `event=hub_error`, and `hubs_ok=` below the total, in the `--once` log), even though the hubs that answered were still read and, with `--once`, posted. `--once` also exits 1 when its post was not fully delivered (`event=post_failed`). They exit 0 only when every hub in `SENSOR_BRIDGE_HUBS` answered (and, for `--once`, everything was delivered). So exit 1 with `hubs_ok=2/3` and no `post_failed` means one hub is unreachable (see [Troubleshooting](TROUBLESHOOTING.md#sensors-show-no-data)), not that the others are broken:

   ```bash
   bash scripts/compose.sh --profile sensors run --rm sensor-bridge --check-config
   bash scripts/compose.sh --profile sensors run --rm sensor-bridge --once --dump
   bash scripts/compose.sh --profile sensors run --rm sensor-bridge --once
   bash scripts/compose.sh --profile sensors run --rm sensor-bridge --once   # again at once: event=once ... posts=0 (nothing changed)
   ```

4. **Start it:** `bash scripts/compose.sh --profile sensors up -d --wait sensor-bridge`.
   The first start builds the image (network needed).
5. **Turn the capability on**, so the app shows the screen, and restart the
   function runtime (the manifest is mounted as a file; a running container
   keeps the old one):

   ```bash
   node scripts/set-capability.mjs sensors on
   bash scripts/compose.sh restart functions
   ```

   Check that the capability is on: the public configuration on the local gateway must show `capabilities.sensors` as `true`
   (`featureFlags.sensor_monitoring` in the same answer is an unrelated flag and stays `false`):

   ```bash
   curl -fsS http://127.0.0.1:18000/functions/v1/get-public-config | grep -o '"sensors":[a-z]*'
   ```

   No output means the request failed or the manifest has no `sensors` capability: run the doctor. The line must read `"sensors":true`. (If it shows `false`, the `functions` restart was missed or the command did not run on
   this installation.)

   **The sensor Slack webhook (required when Slack alerts are on).** If Slack alerts are enabled for the facility and sensors are on, a separate Slack webhook for sensor alerts is required: create a second incoming webhook (for the channel the people who watch the cold rooms follow) and give it to setup with `--sensor-webhook-file`. Rerun setup with your usual inputs plus the new option, for example:

   ```bash
   bash setup.sh --operator --state-dir "$WAREHOUSE_STATE_DIR" --admin-phone 91XXXXXXXXXX --admin-name 'Warehouse Administrator' \
     --alert-webhook-file /secure/warehouse-slack-webhook.txt \
     --sensor-webhook-file /secure/warehouse-sensor-slack-webhook.txt
   ```

   The file is private (mode 0600, outside the checkout, one line) and must hold a different URL from the facility webhook. Without it the
   sensor alerts go to the facility channel, the doctor warns, and `set-capability.mjs sensors on` and the end of `setup.sh` print a notice ([MONITORING.md](MONITORING.md#alert-delivery)). Test it with
   `node scripts/watch.mjs test-message sensors` (prints the HTTP status Slack answered; the message must arrive in the sensor channel).
6. **Verify that readings arrive (required).** Only if you configured sensors: the install is not done until this
   passes. The first `--once` of step 3 already posted every sensor's current values, so right after `up` the bridge has
   nothing new to send until its next poll: **a quiet first 5 minutes is normal, and a new row per sensor appears about 5
   minutes after `up`.** Wait about 10 minutes, then run the doctor (the quick check) and the SQL below (the proof).

   The sensor webhook: `node scripts/watch.mjs test-message sensors` must print `Slack answered HTTP 200.` and the message must appear in the sensor channel. With Slack alerts on and no sensor webhook stored the doctor warns.

   The doctor: `node scripts/doctor.mjs --local`. While the capability is on it warns, for example
   `Sensors: hub 192.0.2.10 offline for 5 days; newest reading 5 days ago (limit 16 minutes)`, when
   no hub has reported, a hub is offline (the warning says for how long) or silent (online, but the bridge has not posted for it),
   or no reading is newer than the limit. The limit is three times the larger of `SENSOR_BRIDGE_HEARTBEAT_SECONDS` and
   `SENSOR_BRIDGE_POLL_SECONDS` plus one minute: 16 minutes with the defaults (300 and 300). When
   `SENSOR_BRIDGE_HUBS` is set in `compose.env` it also warns that no `sensor-bridge` container exists (an existing container that
   is stopped or unhealthy is reported by the health check). It is a warning only and never stops a setup or upgrade. The 5-minute
   checker judges the same things and sends the alert `sensors_stale` to Slack (after two failing runs in a row, not in the first
   16 minutes after a start), so a bridge that polls dead addresses is noticed without anyone running the doctor. The cause
   is usually a hub whose address changed ([Troubleshooting](TROUBLESHOOTING.md#sensors-show-no-data)).

   The SQL, which must pass:

   ```bash
   bash scripts/compose.sh exec -T db psql -X -q -v ON_ERROR_STOP=1 -U supabase_admin -d postgres <<'SQL'
   -- 1. every hub, and when the bridge last reported for it
   SELECT hub_id, host, online, last_seen_at, now() - last_seen_at AS age FROM sensor_hubs ORDER BY host;
   -- 2. every sensor, and the rows stored for it in the last 15 minutes (online state is in sensor_status, not sensor_devices)
   SELECT s.device_name, s.connectivity_status, s.stale, s.health_status, s.temperature, s.humidity, s.last_seen_at,
          (SELECT count(*) FROM sensor_readings r
            WHERE r.device_id = s.device_id AND r.recorded_at > now() - interval '15 minutes') AS readings_15m
     FROM sensor_status s ORDER BY s.device_name;
   -- 3. the key is in use
   SELECT label, last_used_at, revoked_at FROM warehouse_security.sensor_ingest_keys ORDER BY created_at;
   SQL
   ```

   Expected, about 10 minutes after `up`: query 1 has one row per address in `SENSOR_BRIDGE_HUBS`, `online` true and `age` under about 6 minutes; query 2 has a row for each sensor that reports, with `connectivity_status` `ONLINE`, `stale` false, `health_status` `healthy` and `readings_15m` of 1 or more (a new row about every 5 minutes); query 3 shows your key's `last_used_at` within the last few minutes and `revoked_at` empty. If a configured hub has no row or `online` false, or a sensor that reports still has `readings_15m` 0 after 15 minutes, do not go on: read the bridge log (`bash scripts/compose.sh --profile sensors logs --tail 50 sensor-bridge`) and [Troubleshooting](TROUBLESHOOTING.md#sensors-show-no-data).

   What the rows can show besides that:
   - **A sensor with no row, or an old one.** The bridge stores nothing for a sensor its hub reports as offline (flat battery, out of range; the log says `event=sensor_offline`). A sensor that has never reported has no row in query 2; one that reported before keeps its row, with `connectivity_status` `STALE`, `stale` true, `health_status` `offline`, an old `last_seen_at` and `readings_15m` 0. So query 2 can have fewer good rows than sensors installed: check those sensors at the hub. The sensors of a hub that is offline show `OFFLINE`, and those of a hub that was never reached have no row.
   - **A hub row whose `hub_id` is an IP address** (for example `192.0.2.10`, `online` false) is an address the bridge never reached: the address stands in for the id. If that address is still in `SENSOR_BRIDGE_HUBS`, it is a fault: fix the address or the Tapo login. If the hub was later found at another address (claimed, see [Keep the hub addresses fixed](#keep-the-hub-addresses-fixed)), the row is a harmless leftover. Either way the row is never removed by itself: delete it as in Troubleshooting, "The doctor keeps warning about a hub that is gone". `--forget-hub` does not remove it.

   Read the online state from `sensor_status`: `connectivity_status` is `ONLINE`, `STALE` (no report within the sensor's staleness limit, 30 minutes by default), `OFFLINE` (its hub is offline) or `UNKNOWN` (never seen). The column of the same name in `sensor_devices` is not maintained and stays `UNKNOWN`.
7. **Take a backup:** `npm run db:backup` (the sensor webhook URL is a secret and is not in a backup: after `db:restore-host`, give it to setup again with `--sensor-webhook-file`). The backup stops the services for about half a minute; a bridge that is
   running logs one or two `post_failed` meanwhile (the gateway is down), keeps the reading in its queue and delivers it by itself
   afterwards: harmless. (Take the backup before step 4 if you prefer a log without it.) `db:restore` refuses a backup whose
   `instance.json` or `compose.env` differs from the state, so a backup taken
   before steps 2 and 5 can be restored only with `db:restore-host` (or with
   `--restore-config`, which brings back the old configuration).

To turn sensors off: `node scripts/set-capability.mjs sensors off`, restart
`functions`, `bash scripts/compose.sh --profile sensors rm -sf sensor-bridge`,
revoke the key, and take a backup. Stored readings stay.

## Run it as its own Compose project

The same image runs on any Docker host on the hubs' network, posting to the
installation's public address through the tunnel. Run only one bridge per hub:
two bridges would each send their own observation times.

1. **Mint a key** on the installation the bridge posts to (as in
   [Ingest keys](#ingest-keys), on that installation's host), and keep it for
   step 3 only.
2. **Make a private folder** from `docker/sensor-bridge/` of this repository:

   ```bash
   mkdir -p ~/sensor-bridge && cd ~/sensor-bridge
   cp /path/to/repo/docker/sensor-bridge/docker-compose.standalone.yml docker-compose.yml
   cp /path/to/repo/docker/sensor-bridge/sensor-bridge.env.example sensor-bridge.env
   chmod 600 sensor-bridge.env
   echo "SENSOR_BRIDGE_SOURCE=/path/to/repo/docker/sensor-bridge" > .env
   ```

3. **Configure** `sensor-bridge.env` with an editor: `SENSOR_BRIDGE_HUBS`,
   `TAPO_USERNAME`, `TAPO_PASSWORD`, `SENSOR_INGEST_KEY` (step 1) and
   `SENSOR_INGEST_URL=https://<facility origin>/functions/v1/ingest-sensor-readings`;
   the optional variables are those of the table above. As in `compose.env`, a
   password that contains `$`, a quote, or a space followed by `#` goes in
   single quotes.
4. **Look, post once, start:**

   ```bash
   docker compose build
   docker compose run --rm sensor-bridge --check-config
   docker compose run --rm sensor-bridge --once --dump
   docker compose run --rm sensor-bridge --once     # event=once hubs_ok=N/N posts=... accepted=...
   docker compose run --rm sensor-bridge --once     # again at once: posts=0
   docker compose up -d
   docker compose logs -f
   ```

   The queue and change detector live in the volume `sensor-bridge_data`;
   `docker compose down` keeps it, `down -v` deletes it with anything not yet
   delivered. `docker/sensor-bridge/README.md` describes every setting.

   Verify ingest as in step 6 above, with the SQL run on the installation's host: the same must-pass check applies to a
   separate bridge.

   The doctor judges this bridge by the data alone: keep `SENSOR_BRIDGE_HUBS` empty in the installation's `compose.env` (the
   container is checked only for the profile way above, where a missing one would otherwise be a false alarm). The doctor reads
   the limit from `compose.env`: copy a raised `SENSOR_BRIDGE_HEARTBEAT_SECONDS` or `_POLL_SECONDS` there too, or
   accept the 16 minute limit.

## What is in a backup

`compose.env`, and so every backup, holds `TAPO_PASSWORD` and
`SENSOR_INGEST_KEY`. Stored readings, `sensor_latest` and `sensor_hubs` are in
the database dump. The `sensor-bridge-data` volume (queue and change detector)
is not backed up, like the print spool: readings the bridge had not delivered
when a host was lost are lost; a restored host's bridge starts with an empty
queue and sends every sensor's current values once. `db:restore-host` keeps the
volume when one is left (it holds no database state).

## Keep the hub addresses fixed

The H200 has no setting for a fixed address, so after a power cut or a router reboot a hub can come back on a new DHCP address. Give
each hub a **DHCP reservation on the router, by the hub's MAC address**, and choose an address outside the router's DHCP pool. Find
the MAC in the router's client list, or after a ping with `ip neigh show <address>`. Some Tapo firmware has been reported to ignore
a reservation after an update, so a reservation is the first line of defence, not a guarantee.

If an address changes anyway, the bridge finds the hub again by itself, with no operator action: while a hub is offline it sweeps
`SENSOR_BRIDGE_SCAN` (by default the /24 of each address in `SENSOR_BRIDGE_HUBS`) at most every `SENSOR_BRIDGE_RELOCATE_SECONDS`,
with plain TCP connects to port 443 and a login with the Tapo account, so it works in Docker and under WSL2. The hub is recognised by
its own id, not its address. The log shows `event=hub_moved hub=<id> old=<address> new=<address>`, the hub's row in `sensor_hubs`
follows to the new address and queued readings are kept; the move is stored, so a restart of the bridge keeps it. The sweep runs in
the background: the other hubs and the delivery carry on while it runs. A missed reservation therefore costs minutes, not days: after
a router reboot expect readings back in about 15 to 25 minutes with the default 300 second poll (three failed polls, then a sweep,
then a reconnect), and one `sensors_stale` alert before it recovers.

A hub that was never reached (so its id is not known) is **claimed**, with a warning `event=hub_moved ... claimed=true`, only if the
device is a Tapo H100 or H200 hub, logs in with the account, reports at least one temperature or humidity sensor, and no other
entry follows it. A hub of another facility on the same Tapo account would also qualify, so on an account shared between sites
give every hub an entry in `SENSOR_BRIDGE_HUBS` that has been reached once, or set `SENSOR_BRIDGE_SCAN` to your own network.
The claimed hub's earlier row, named by the address that never answered, stays until you remove it (TROUBLESHOOTING.md). To undo a
wrong claim, stop the bridge and run (the entry is the address as written in `SENSOR_BRIDGE_HUBS`; for the stack, with the sensors
profile, otherwise in the bridge's own folder):

```bash
bash scripts/compose.sh --profile sensors run --rm sensor-bridge --forget-hub 192.0.2.10
bash scripts/compose.sh --profile sensors up -d sensor-bridge
```

It deletes the entry's stored hub id (`hub_id:<address>`) and stored move (`host_of:<id>`) in the state volume and nothing else;
the entry then starts again as never reached. Fix the configuration first, or the entry may claim the same hub again.

**What the sweep sends.** The sweep makes a plain TCP connect to port 443 of every address in `SENSOR_BRIDGE_SCAN` (at most 1024
addresses) and, at each address that answers, tries the hub login with the Tapo account. That login sends the account e-mail
address, inside TLS that does not check the certificate, to every such host on the scanned networks (a router, a camera, a
printer) while a hub is being searched for; the password itself is never sent: the sweep refuses python-kasa's "less secure" login, which
would send an MD5 hash of it, and uses only the challenge login (a device that plays along with the challenge receives a salted
hash response, not the password). An address that refuses the login is skipped for the next six
sweeps so that another account's device is not locked out. To limit this, set `SENSOR_BRIDGE_SCAN` to the smallest network that holds
the hubs, for example the hubs' own /28, or to `off`. Details: `docker/sensor-bridge/README.md`.

## Troubleshooting

See [TROUBLESHOOTING.md](TROUBLESHOOTING.md#sensors-show-no-data). The Slack alert `sensors_stale` (docs/MONITORING.md) and the
warning of `node scripts/doctor.mjs --local` have the same causes; the doctor names each fault and the command to read the bridge log.

## Licence

`docker/sensor-bridge/` is licensed **GPL-3.0-or-later**
(`docker/sensor-bridge/LICENSE`) because it uses python-kasa (GPL-3.0). The
rest of this repository stays MIT: the bridge is a separate program that talks
to the backend over HTTP only. The built image is published with each release
since `v0.7.0-rc.1`, as `ghcr.io/gurucold/supabase-warehouse-template/sensor-bridge`.
Its complete source is in this repository at the release's tag: the bridge in
`docker/sensor-bridge/`, python-kasa as its makers' archive of the installed
version in `docker/sensor-bridge/licences/source/` (from the first release after
2026-12-22; the image then holds both too, with the licences of its other
packages: `/usr/share/licenses/warehouse/NOTICE.txt`). Whoever hands the image on
passes that source on with it; running it on your own premises asks for nothing.
See [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).
