// Per-sensor alerts for the 5-minute checker (scripts/watch.mjs, checkSensorAlerts and checkSensorDrops): a sensor outside its
// temperature limits for a set time, a sensor that stopped reporting while its hub is up, an excursion that was over before a check could
// see it (WH-713), and readings the sensor bridge dropped.
// Pure functions plus the queries; docs/SENSORS.md ("Alerts") and docs/MONITORING.md describe the rules.
//
// Settings (config/compose.env, the facility's settings): WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES (default 15) and
// WAREHOUSE_SENSOR_SILENT_MINUTES (default 30), whole minutes from 1 to 1440; anything else means the default.

export const DEFAULT_OUT_OF_RANGE_MINUTES = 15;
export const DEFAULT_SILENT_MINUTES = 30;

export function sensorAlertMinutes(env = {}) {
  const read = (name, fallback) => {
    const text = String(env[name] ?? '').trim();
    const n = /^\d{1,4}$/.test(text) ? Number(text) : NaN;
    return n >= 1 && n <= 1440 ? n : fallback;
  };
  return {
    outMinutes: read('WAREHOUSE_SENSOR_OUT_OF_RANGE_MINUTES', DEFAULT_OUT_OF_RANGE_MINUTES),
    silentMinutes: read('WAREHOUSE_SENSOR_SILENT_MINUTES', DEFAULT_SILENT_MINUTES),
  };
}

// One answer from the database: each active sensor that has reported, with its limits (null when not set), the age of its last
// reading, its hub's state, and (only for a sensor with a limit) its newest 500 temperatures of the last 2 days, newest first.
// batch_age_s: how long ago the newest reading was stored, when it came in one go with the reading before it (a bridge that sends what it
// had to keep), else null. Only what was stored in the last 10 minutes is looked at (moreToCome ends by it): for a sensor silent for weeks the newest
// two would be searched through all that the others sent since. Ages are computed by the database, so a skewed host clock does not matter;
// now_ms is the moment they count from, for the times in the texts.
export const SENSOR_ALERTS_SQL = "SELECT coalesce(json_agg(json_build_object('id', d.id, 'name', d.device_name, 'location', d.location, "
  + "'lo', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_min') = 'number' THEN (d.alert_config ->> 'temperature_min')::numeric END, "
  + "'hi', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_max') = 'number' THEN (d.alert_config ->> 'temperature_max')::numeric END, "
  + "'now_ms', floor(extract(epoch FROM now()) * 1000)::bigint, "
  + "'reading_age_s', greatest(0, extract(epoch FROM now() - d.last_reading_at))::bigint, "
  + "'hub_online', h.online, 'hub_age_s', greatest(0, extract(epoch FROM now() - h.last_seen_at))::bigint, "
  + "'batch_age_s', (SELECT CASE WHEN count(*) = 2 AND max(b.recorded_at) - min(b.recorded_at) < interval '1 minute' "
  + "THEN greatest(0, extract(epoch FROM now() - max(b.recorded_at)))::bigint END FROM (SELECT r.recorded_at FROM public.sensor_readings r "
  + "WHERE r.device_id = d.id AND r.recorded_at > now() - interval '10 minutes' ORDER BY r.measured_at DESC LIMIT 2) b), "
  + "'readings', CASE WHEN jsonb_typeof(d.alert_config -> 'temperature_min') = 'number' OR jsonb_typeof(d.alert_config -> 'temperature_max') = 'number' "
  + "THEN coalesce((SELECT json_agg(json_build_object('t', x.temperature, 'age_s', greatest(0, extract(epoch FROM now() - x.measured_at))::bigint) ORDER BY x.measured_at DESC) "
  + "FROM (SELECT r.temperature, r.measured_at FROM public.sensor_readings r WHERE r.device_id = d.id AND r.temperature IS NOT NULL "
  + "AND r.recorded_at > now() - interval '2 days' ORDER BY r.recorded_at DESC LIMIT 500) x), '[]'::json) ELSE '[]'::json END) "
  + "ORDER BY d.device_name, d.id), '[]'::json) FROM public.sensor_devices d LEFT JOIN public.sensor_hubs h ON h.hub_id = d.hub_id "
  + "WHERE d.active AND d.last_reading_at IS NOT NULL";

// Replays the readings (oldest first) as a state machine. Out of range for outS seconds raises the alert; back inside for outS
// seconds clears it; a short stretch inside does not clear it, and a short one outside does not raise it.
// `readings` is newest first, [{ t, age_s }]. Returns { raised, outSinceAge, newest } where outSinceAge is the age of the first
// reading of the current stretch outside the limits (null when none). The time since the newest reading counts as spent where that reading
// was; with clock: false it does not count, and only the readings themselves raise or clear.
const outside = (t, lo, hi) => (lo != null && t < lo) || (hi != null && t > hi);
export function rangeState(readings, lo, hi, outS, { clock = true } = {}) {
  const isOut = t => outside(t, lo, hi);
  let raised = false;
  let outSince = null;   // age of the first out-of-range reading of the stretch
  let inSince = null;    // age of the first in-range reading after a raised stretch
  for (let i = readings.length - 1; i >= 0; i--) {
    const { t, age_s: age } = readings[i];
    if (isOut(Number(t))) {
      inSince = null;
      outSince ??= age;
      if (outSince - age >= outS) raised = true;
    } else if (raised) {
      inSince ??= age;
      if (inSince - age >= outS) { raised = false; outSince = null; inSince = null; }
    } else outSince = null;
  }
  if (!clock) return { raised, outSinceAge: outSince, newest: readings[0] ?? null };
  // The stretch still running at this moment counts up to now.
  if (outSince !== null && !raised && inSince === null && readings.length && isOut(Number(readings[0].t)) && outSince >= outS) raised = true;
  if (raised && inSince !== null && inSince >= outS) { raised = false; outSince = null; }
  return { raised, outSinceAge: outSince, newest: readings[0] ?? null };
}
// Whether the readings themselves end with outS seconds inside the limits (or were never outside).
function backInside(readings, lo, hi, outS) {
  const last = readings.findIndex(r => outside(Number(r.t), lo, hi));   // the newest reading outside
  return last < 0 || (last > 0 && readings[last - 1].age_s - readings[0].age_s >= outS);
}

// WH-723: the times a person reads are India time, written as in the temperature report (timeText, functions/_shared/temperature-report-pdf.ts):
// 23-12-2026 02:40. India is at +05:30 all year, so neither the host's time zone nor its language data is asked.
const INDIA_OFFSET_MS = 330 * 60 * 1000;
const indiaClock = ms => new Date(ms + INDIA_OFFSET_MS).toISOString().replace(/^(\d+)-(\d\d)-(\d\d)T(\d\d:\d\d).*$/, '$3-$2-$1 $4');
const indiaTime = ms => `${indiaClock(ms)} India time`;
const label = d => `${d.name}${d.location ? ` (${d.location})` : ''}`;

// WH-713: why a sensor's newest reading may be old although the sensor reports, or null. The bridge keeps what it cannot send and sends it,
// oldest first, when it can again, so nobody knows yet what the sensor measured in between.
//   'stopped'   the services that take readings in are stopped by the backup (feed.held), or they started less than the reading limit ago
//               (feed.sinceMs) and the sensor's hub has not been heard from since
//   'arriving'  the kept readings are coming in at this moment: the newest one is older than the limit and was stored just now, in a batch
const JUST_STORED_S = 120;
export function readingsGap(d, { nowMs, feed = null, limitSeconds }) {
  if (feed?.held) return 'stopped';
  if (Number.isFinite(feed?.sinceMs) && nowMs - feed.sinceMs < limitSeconds * 1000 && !(nowMs - Number(d.hub_age_s ?? Infinity) * 1000 >= feed.sinceMs)) return 'stopped';
  if (Number(d.reading_age_s) > limitSeconds && Number(d.batch_age_s ?? Infinity) < JUST_STORED_S) return 'arriving';
  return null;
}
// WH-772: more of a sensor's kept readings are on their way, whatever the age of the newest one: when its batch was stored it was already older than
// one reading interval (the limit is three of them and a minute), and that was just now, or it is the last the hub's bridge has sent. A bridge whose
// next batch is refused or lost tries again after 15 seconds, then ever later, 10 minutes at most. A bridge that has stopped is not waited for: batch_age_s is
// null 10 minutes after the last batch.
export const moreToCome = (d, limitSeconds) => {
  const stored = Number(d.batch_age_s ?? Infinity);
  return Number(d.reading_age_s) - stored > limitSeconds / 3 && (stored < JUST_STORED_S || Number(d.hub_age_s) >= stored);
};

// The failing alerts for the sensors: [{ id, summary, detail, repeatHours }]. A sensor not listed is fine (its alert, if any,
// clears). `limitSeconds` is the checker's reading limit (scripts/sensors-check.mjs): a hub not heard from within it is down, and the
// existing sensors_stale alert says so, so its sensors raise no silence alert of their own.
// While a sensor's readings are held up (readingsGap; `feed` is what the checker knows of the services) its alerts are neither cleared for
// want of a reading nor raised for silence: { id, hold: true } leaves one as it is. A sensor whose last known reading is outside its limits is
// alerted as at any other time, and so is one that had been quiet for longer than the limit when its hub last reported: neither is the stop's doing.
// While more readings are to come (moreToCome) only readings end an excursion, not the time since the newest: an alert cleared by the clock would be
// posted again with the next batch. Such an excursion is alerted, not held, so that one nobody was told of is not late.
export function sensorAlerts({ devices, nowMs, outMinutes, silentMinutes, limitSeconds, feed = null }) {
  const out = [];
  const once = 24 * 365;   // "posts once": a repeat a year later is the practical meaning
  for (const d of devices) {
    const lo = d.lo ?? null, hi = d.hi ?? null;
    // The time of a reading from its age. The bridge measures at whole seconds and ages are rounded to one, so this is the reading's own time: the minute
    // is the one the temperature report shows.
    const timeOf = ageS => indiaTime(Math.round(Number(d.now_ms ?? nowMs) / 1000 - ageS) * 1000);
    const gap = readingsGap(d, { nowMs, feed, limitSeconds });
    if (lo !== null || hi !== null) {
      const range = [d.readings ?? [], lo === null ? null : Number(lo), hi === null ? null : Number(hi), outMinutes * 60];
      const byReadings = rangeState(...range, { clock: false });   // what the readings say without the time since the newest
      const coming = gap === 'arriving' || moreToCome(d, limitSeconds);
      const s = !gap && coming && byReadings.raised ? byReadings : rangeState(...range);
      const known = gap ? byReadings.raised : s.raised;
      if (s.raised && s.newest && (known || gap !== 'arriving')) {
        const t = Number(s.newest.t);
        const where = hi !== null && t > Number(hi) ? `above its highest limit ${hi} C` : lo !== null && t < Number(lo) ? `below its lowest limit ${lo} C`
          : `back inside its limits (${lo ?? 'none'} to ${hi ?? 'none'} C) for less than ${outMinutes} minutes`;
        out.push({ id: `sensor_range:${d.id}`, repeatHours: once, outSinceAge: s.outSinceAge ?? s.newest.age_s,
          summary: `Temperature alarm: ${label(d)} reads ${t} C, ${where}`,
          detail: `Outside its limits since ${timeOf(s.outSinceAge ?? s.newest.age_s)}; newest reading ${t} C at ${timeOf(s.newest.age_s)}. Limits ${lo ?? 'none'} to ${hi ?? 'none'} C; alerts after ${outMinutes} minutes outside, clears after ${outMinutes} minutes inside.` });
      } else if (s.raised || known || (coming && !backInside(...range))) out.push({ id: `sensor_range:${d.id}`, hold: true });
    }
    const hubUp = d.hub_online === true && Number(d.hub_age_s) <= limitSeconds;
    const silent = Number(d.reading_age_s) >= silentMinutes * 60;
    const quietBefore = gap === 'stopped' && Number(d.reading_age_s) - Number(d.hub_age_s) > limitSeconds;
    if (silent && gap && !(hubUp && quietBefore)) out.push({ id: `sensor_silent:${d.id}`, hold: true });
    else if (hubUp && silent) {
      out.push({ id: `sensor_silent:${d.id}`, repeatHours: once,
        summary: `Sensor silent: ${label(d)} sent no reading for ${Math.round(Number(d.reading_age_s) / 60)} minutes`,
        detail: `Last reading at ${timeOf(Number(d.reading_age_s))}; its hub is online. Alerts after ${silentMinutes} minutes; check the sensor's battery and distance from the hub, or set it inactive in the app if it was removed.` });
    }
  }
  return out;
}

// The bridge logs `event=readings_dropped reason=<reason> hub=<id> dropped=<n>` for each batch it drops (docker/sensor-bridge).
// Returns { total, byReason } over the given log text.
export function droppedFromLog(text) {
  const byReason = {};
  let total = 0;
  for (const m of String(text ?? '').matchAll(/event=readings_dropped reason=(\S+) hub=\S+ dropped=(\d+)/g)) {
    const n = Number(m[2]);
    byReason[m[1]] = (byReason[m[1]] ?? 0) + n;
    total += n;
  }
  return { total, byReason };
}

export function droppedSummary({ total, byReason }) {
  const parts = Object.entries(byReason).map(([reason, n]) => `${n} ${reason.replace(/_/g, ' ')}`);
  return `Sensor bridge dropped ${total} reading${total === 1 ? '' : 's'} in the last 24 hours (${parts.join('; ')})`;
}

// WH-157 (migration 186): the stretches of out-of-range and no-reading time are brought up to date at the start of every check, with the
// facility's alert minutes (also stored for the daily retention run). The minutes come from sensorAlertMinutes, whole numbers 1-1440.
export const refreshStretchesSql = ({ silentMinutes, outMinutes }) =>
  `SELECT warehouse_maintenance.refresh_sensor_stretches(now(), ${Number(silentMinutes)}, ${Number(outMinutes)})`;

// The sensor alerts whose start was just posted, could not be posted ('failed') or had no channel ('no_channel'), as the entries of
// warehouse_maintenance.record_sensor_alert_posts: [{ device_id, alert, since, at, via, state }]. `ids` are alert ids (others are left
// out: only sensor_range:<id>, sensor_silent:<id> and sensors_stale mark stretches); `alerts` is the checker's state (data.alerts), whose
// firingSince bounds the out-of-range stretches one alert covers; `at` is the time in ms.
export function stretchAlertPosts(ids, alerts, { at, via = null, state }) {
  const posts = [];
  for (const id of ids) {
    const m = /^(sensor_range|sensor_silent):([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/i.exec(String(id));
    const alert = m ? (m[1] === 'sensor_range' ? 'range' : 'silent') : id === 'sensors_stale' ? 'hub' : null;
    if (!alert) continue;
    const since = alerts?.[id]?.firingSince;
    posts.push({
      device_id: m ? m[2].toLowerCase() : null, alert, since: Number.isFinite(since) ? new Date(since).toISOString() : null,
      at: new Date(at).toISOString(), via: state === 'no_channel' ? null : via, state,
    });
  }
  return posts;
}
export const RECORD_ALERT_POSTS_SQL = "SELECT warehouse_maintenance.record_sensor_alert_posts(:'posts'::jsonb)";

// ---- WH-713: an excursion that was over before a check could see it ----
// No check runs while a setup, a restore, an upgrade or another operator command holds the lock, nor while the checker is off, and the
// readings of a stop arrive after it. The stretches of migration 186 hold every excursion whatever the checker did, so after each refresh the
// checker looks at the stretches it has not dealt with yet and posts, once, those that reached the alert time and are over.
//   What it has dealt with is in its state, per sensor: `through`, the start of the newest stretch settled (told, too short, muted, too
//   old). A stretch that began later is new, however late its readings arrived. `since` is the start of all this: a stretch that ended
//   before it is not looked at. Both are times of the readings and the database, never of the host.
//   A lost or older state file has neither. `since` is then the last time the stretches were refreshed (by the run before), at most a day
//   back, so what happened during an upgrade to this version is found and nothing older. The alert recorded on the stretch
//   (alert_state) keeps one that was posted from being posted again.
export const ENDED_SINCE_SQL = "SELECT floor(extract(epoch FROM CASE WHEN s.recorded_through IS NULL THEN now() "
  + "ELSE greatest(s.recorded_through, now() - interval '24 hours') END) * 1000)::bigint FROM warehouse_security.sensor_record_settings s";
// The feed takes readings up to 30 days late, so an excursion that ended longer ago is no news.
export const ENDED_MAX_AGE_MS = 31 * 24 * 60 * 60 * 1000;
// At most this many in one message, the oldest first; the rest go with the next runs.
export const ENDED_PER_POST = 20;

// psql variables: through (JSON, sensor id -> ISO time), since (ISO time), out (outMinutes). One object: now, and each sensor with stretches not dealt with, oldest
// first: from, to (null while it goes on), last_out (its last reading outside), inside_to (the last reading back inside before the next
// stretch). A stretch may be the rest of an excursion that was told, however long ago that began: the stretches before the first of them come along
// as far back as the sensor was never inside for `out` minutes in between (as a rule none or one; 500 at most, days of a reading that flaps).
// The upper bounds are coalesce(.., 'infinity') and not IS NULL OR: only so does an index bound each search at both ends.
export const ENDED_STRETCHES_SQL = `SELECT json_build_object('now', now(), 'sensors', coalesce(json_agg(json_build_object(
  'id', d.id, 'name', d.device_name, 'location', d.location, 'active', d.active, 'stretches', n.list) ORDER BY d.device_name, d.id), '[]'::json))
FROM public.sensor_devices d
LEFT JOIN jsonb_each_text(:'through'::jsonb) w ON w.key = d.id::text
CROSS JOIN LATERAL (
  SELECT min(s.started_at) AS first_from FROM warehouse_security.sensor_stretches s
  WHERE s.device_id = d.id AND s.kind IN ('too_warm', 'too_cold') AND s.source = 'raw'
    AND s.started_at > coalesce(w.value::timestamptz, :'since'::timestamptz - interval '31 days')
    AND date_trunc('milliseconds', s.started_at) > coalesce(w.value::timestamptz, '-infinity')
    AND (s.ended_at IS NULL OR s.ended_at > :'since'::timestamptz)) f
CROSS JOIN LATERAL (
  WITH RECURSIVE back(from_at, steps) AS (
    SELECT f.first_from, 0
    UNION ALL
    SELECT p.started_at, b.steps + 1 FROM back b CROSS JOIN LATERAL (
      SELECT s.started_at, s.ended_at FROM warehouse_security.sensor_stretches s
      WHERE s.device_id = d.id AND s.kind IN ('too_warm', 'too_cold') AND s.source = 'raw' AND s.started_at < b.from_at
      ORDER BY s.started_at DESC LIMIT 1) p
    WHERE b.steps < 500 AND coalesce((SELECT max(r.measured_at) FROM public.sensor_readings r WHERE r.device_id = d.id AND r.temperature IS NOT NULL
      AND r.measured_at >= p.ended_at AND r.measured_at < b.from_at) < p.ended_at + make_interval(mins => :out), true))
  SELECT min(b.from_at) AS lead_from FROM back b WHERE f.first_from IS NOT NULL) l
CROSS JOIN LATERAL (
  SELECT json_agg(json_build_object('kind', x.kind, 'from', x.started_at, 'to', x.ended_at, 'worst', x.worst,
      'limit', x.limit_value, 'beyond', x.beyond, 'alert', x.alert_state,
      'last_out', (SELECT max(r.measured_at) FROM public.sensor_readings r WHERE r.device_id = d.id AND r.temperature IS NOT NULL
        AND r.measured_at >= x.started_at AND r.measured_at < coalesce(x.ended_at, 'infinity')),
      'inside_to', (SELECT max(r.measured_at) FROM public.sensor_readings r WHERE r.device_id = d.id AND r.temperature IS NOT NULL
        AND r.measured_at >= x.ended_at AND r.measured_at < coalesce(x.next_from, 'infinity'))) ORDER BY x.started_at) AS list
  FROM (SELECT s.*, lead(s.started_at) OVER (ORDER BY s.started_at, s.id) AS next_from FROM warehouse_security.sensor_stretches s
    WHERE s.device_id = d.id AND s.kind IN ('too_warm', 'too_cold') AND s.source = 'raw'
      AND s.started_at >= l.lead_from) x) n
WHERE f.first_from IS NOT NULL`;

// The stretches of ENDED_STRETCHES_SQL as excursions, by the rules of rangeState: an excursion is raised when its readings outside span
// outMinutes, and over once the sensor has been back inside for outMinutes; a shorter return inside keeps it one excursion.
//   through   sensor id -> ms, since: ms (see above)
//   standing  sensors whose range alert was firing and posted when this run began: id -> start (ms) of the stretch it named, or null when
//             that is not known (a state file from before this)
//   live      sensor id -> age in seconds of the start of the excursion the range alert names in this run: that alert tells it
//   waiting   ids of the sensors with readings still to come (readingsGap): only a reading ends their excursions, not the time since
// Returns, for each sensor: { id, last, open, live, renewed, ended }. `last`: the start of its newest stretch; `open`: the start of the first excursion
// not told yet that is not over or that this run's alert tells, or null; `live`: the stretches that alert tells; `renewed`: the alert stands for an
// earlier excursion, which was over (outMinutes back inside) before the one it names now began, so that one is still to be posted; `ended`: the excursions
// to post, oldest first, each { id, sensor, from, last, parts, summary, detail } (`parts`: its stretches, `last`: the start of the newest of them; times in ms).
const told = state => state === 'posted' || state === 'no_channel';
export function endedExcursions({ sensors, nowMs, since, through = {}, standing = new Map(), live = new Map(), waiting = new Set(), outMinutes }) {
  const outMs = outMinutes * 60 * 1000;
  const ms = value => (value == null ? null : Date.parse(value));
  return sensors.map(d => {
    const settled = through[d.id] ?? (standing.has(d.id) ? since : -Infinity);
    const liveFrom = live.has(d.id) ? nowMs - live.get(d.id) * 1000 : Infinity;
    const list = d.stretches.map(s => ({ ...s, start: ms(s.from), end: ms(s.to), lastOut: ms(s.last_out), insideTo: ms(s.inside_to) }));
    const ended = [], tells = [];
    const keys = parts => parts.map(p => ({ device_id: d.id, kind: p.kind, started_at: p.from }));
    let open = null;
    let run = null;   // the excursion being put together: { from, end, insideTo, raised, told, parts }
    const named = standing.get(d.id) ?? null;
    let carried = false;   // the standing alert named the stretch, or one before it without outMinutes back inside in between: that alert goes on through it
    const over = () => {
      if (run.end > liveFrom) tells.push(...keys(run.parts));
      if (!run.raised || run.told || run.end <= since || d.active !== true) return;
      if (run.end > liveFrom) { open ??= run.from; return; }
      const worst = run.parts.reduce((a, b) => (Number(b.beyond) > Number(a.beyond) ? b : a));
      ended.push({
        id: `sensor_range:${d.id}`, sensor: d.id, from: run.from, last: run.parts.at(-1).start, parts: keys(run.parts),
        // Posted under the heading of a recovery. "Past": the room may be outside again by now. The reading and the times are two statements: an
        // excursion may hold short returns inside, or a warm and a cold part.
        summary: `Past temperature alarm: ${label(d)} reached ${Number(worst.worst)} C, ${worst.kind === 'too_warm' ? 'above its highest' : 'below its lowest'} limit ${Number(worst.limit)} C`,
        detail: `Outside its limits from ${indiaClock(run.from)} to ${indiaTime(run.end)}. No alert could be sent at the time.`,
      });
    };
    for (const s of list) {
      // Back inside in between (insideTo): long enough ends the excursion; any reading inside ends one that was not raised.
      const back = run && run.insideTo !== null ? run.insideTo - run.end : -1;
      if (back >= outMs) carried = false;
      if (back >= 0 && (!run.raised || back >= outMs)) { over(); run = null; }
      run ??= { from: s.start, raised: false, told: false, parts: [] };
      run.parts.push(s);
      run.end = s.end; run.insideTo = s.insideTo;
      if (s.lastOut !== null && s.lastOut - run.from >= outMs) run.raised = true;
      if (named !== null && s.start <= named) carried = true;
      // While an alert stands, a mark on a stretch it does not go on through is not believed: the refresh copies the mark of a stretch that was still open
      // to every stretch after it.
      if ((told(s.alert) && (named === null || carried)) || s.start <= settled || s.start === named) run.told = true;
    }
    const until = waiting.has(d.id) ? run.insideTo : nowMs;
    if (run.end === null || (run.raised && until - run.end < outMs)) {
      if (!run.told) open ??= run.from;
      if (live.has(d.id)) tells.push(...keys(run.parts));
    } else over();
    const renewed = live.has(d.id) && named !== null && !carried;   // null: it is not known what the standing alert named, so it may be this one
    return { id: d.id, last: list.at(-1).start, open, live: tells, renewed, ended };
  });
}

// Where a sensor's `through` goes after the run: before the first excursion that is still to be posted, else before the one that goes on and
// was not told (the alert may still never see it), else to its newest stretch. `standing`: its range alert is firing and posted, so what
// that alert names in this run is told.
export function settledThrough({ last, open, live, ended }, standing) {
  const pending = ended.find(e => !e.done);
  if (pending) return pending.from - 1;
  return open === null || (standing && live.length) ? last : open - 1;
}

// Writes on the stretches of excursions posted this way what became of the post, as record_sensor_alert_posts does for an alert's start. That function
// goes by the time of the post: it takes everything that began up to it, so also an excursion that goes on and was not told, and it misses one
// that ended just before the alert's first run, so the stretches an alert tells (`live`) are written this way too. posts: [{ device_id, kind, started_at,
// at, via, state }]. Under the lock of the refresh, which may be writing the same rows again.
export const RECORD_ENDED_POSTS_SQL = `BEGIN;
SELECT pg_advisory_xact_lock(71047);
UPDATE warehouse_security.sensor_stretches s
   SET alert_posted_at = CASE WHEN p.state = 'posted' THEN p.at END, alert_state = p.state, alert_via = p.via
  FROM jsonb_to_recordset(:'posts'::jsonb) AS p(device_id uuid, kind text, started_at timestamptz, at timestamptz, via text, state text)
 WHERE s.device_id = p.device_id AND s.kind = p.kind AND s.started_at = p.started_at
   AND s.alert_posted_at IS NULL AND (p.state = 'posted' OR s.alert_state IS NULL);
COMMIT;
`;
