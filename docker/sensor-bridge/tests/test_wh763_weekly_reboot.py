# SPDX-License-Identifier: GPL-3.0-or-later
# WH-763 W7 + L37:
#  - Weekly hub reboot fires exactly once per planned week (60/60) at both 5-minute and 1-hour poll intervals.
#  - Handles UTC midnight wrap (planned Sunday 23:55 UTC seen on Monday 00:10 UTC).
#  - Persists reboot:{hub_key} before calling client.reboot() so a failed reboot does not crash-loop.
#  - Tracks the hub across an IP move via hub_key so moving IP in the same week does not trigger a second reboot.
#  - config.load() starts cleanly when legacy SENSOR_BRIDGE_POST_SECONDS (even "ten") is present in env.
import asyncio
import datetime
import unittest

from sensor_bridge.config import load
from sensor_bridge.poster import Delivery
from sensor_bridge.queue import Queue, open_db
from sensor_bridge.scheduler import POLLING, REBOOT_LATE, Bridge, HubRunner
from sensor_bridge.state import ChangeDetector

from .fakes import Clock, FakeHub, FakePoster, child, config, env, run_inline

HOST_A = "192.0.2.10"
HOST_B = "192.0.2.20"
HUB_ID = "HUB" + "1" * 37


def _utc_ts(year: int, month: int, day: int, hour: int = 0, minute: int = 0) -> float:
    return datetime.datetime(year, month, day, hour, minute, tzinfo=datetime.timezone.utc).timestamp()


class WeeklyRebootTest(unittest.TestCase):
    def _simulate_60_weeks(self, poll_seconds: int, reboot_cron: str, start_ts: float) -> list[float]:
        """Run a simulated clock for 60 full weeks stepping by poll_seconds (with a 17s offset to avoid exact minute alignment)."""
        cfg = config(
            SENSOR_BRIDGE_POLL_SECONDS=str(poll_seconds),
            SENSOR_BRIDGE_HEARTBEAT_SECONDS=str(max(poll_seconds, 300)),
            SENSOR_BRIDGE_REBOOT_CRON=reboot_cron,
        )
        db = open_db(":memory:")
        queue = Queue(db)
        detector = ChangeDetector(db, cfg.heartbeat_seconds)
        hub = FakeHub(hub_id=HUB_ID, children=[child(1)])
        runner = HubRunner(HOST_A, hub, detector, queue, cfg)
        clock = Clock()
        delivery = Delivery(queue, FakePoster(), cfg.bridge_id, cfg.max_batch, run_inline)
        bridge = Bridge([runner], delivery, queue, clock)

        # Record exact simulated timestamps whenever reboot() is called
        reboot_times: list[float] = []
        orig_reboot = hub.reboot

        async def tracked_reboot():
            reboot_times.append(clock.now)
            await orig_reboot()

        hub.reboot = tracked_reboot

        end_ts = start_ts + 60 * 7 * 86400
        # Start offset by 17 seconds so ticks never land on :00 of the planned minute
        now = start_ts + 17

        async def run():
            nonlocal now
            while now < end_ts:
                clock.now = now
                await bridge.tick()
                now += poll_seconds

        asyncio.run(run())
        return reboot_times

    def test_60_weeks_5_minute_poll_fires_exactly_once_per_week(self):
        # Start Monday 2026-01-05 00:00 UTC; cron = Sunday 03:17 UTC
        start = _utc_ts(2026, 1, 5, 0, 0)
        reboots = self._simulate_60_weeks(poll_seconds=300, reboot_cron="17 3 * * 0", start_ts=start)
        self.assertEqual(len(reboots), 60, f"expected 60 weekly reboots, got {len(reboots)}")
        weeks = {datetime.datetime.fromtimestamp(t, datetime.timezone.utc).isocalendar()[:2] for t in reboots}
        self.assertEqual(len(weeks), 60, "each reboot must fall in a distinct week (never twice in the same week)")
        for t in reboots:
            planned = datetime.datetime.fromtimestamp(t, datetime.timezone.utc)
            self.assertEqual(planned.weekday(), 6)  # Sunday
            self.assertGreaterEqual(planned.hour * 60 + planned.minute, 3 * 60 + 17)
            self.assertLess(planned.hour * 60 + planned.minute, 3 * 60 + 17 + 10)

    def test_60_weeks_1_hour_poll_fires_exactly_once_per_week(self):
        # Start Monday 2026-01-05 00:00 UTC; cron = Wednesday 04:33 UTC (never hit on the exact minute with 1h polls)
        start = _utc_ts(2026, 1, 5, 0, 0)
        reboots = self._simulate_60_weeks(poll_seconds=3600, reboot_cron="33 4 * * 3", start_ts=start)
        self.assertEqual(len(reboots), 60, f"expected 60 weekly reboots at 1h poll, got {len(reboots)}")
        weeks = {datetime.datetime.fromtimestamp(t, datetime.timezone.utc).isocalendar()[:2] for t in reboots}
        self.assertEqual(len(weeks), 60, "each reboot must fall in a distinct week")

    def test_utc_midnight_wrap_fires_once(self):
        # Planned Sunday 2026-01-11 23:55 UTC, first poll after it is Monday 2026-01-12 00:10 UTC
        cfg = config(
            SENSOR_BRIDGE_POLL_SECONDS="300",
            SENSOR_BRIDGE_REBOOT_CRON="55 23 * * 0",
        )
        db = open_db(":memory:")
        queue = Queue(db)
        detector = ChangeDetector(db, cfg.heartbeat_seconds)
        hub = FakeHub(hub_id=HUB_ID, children=[child(1)])
        runner = HubRunner(HOST_A, hub, detector, queue, cfg)
        clock = Clock()
        delivery = Delivery(queue, FakePoster(), cfg.bridge_id, cfg.max_batch, run_inline)
        bridge = Bridge([runner], delivery, queue, clock)

        planned_ts = _utc_ts(2026, 1, 11, 23, 55)
        self.assertEqual(cfg.reboot_cron.latest(_utc_ts(2026, 1, 12, 0, 10), REBOOT_LATE), int(planned_ts))

        async def run():
            # Connect and enter POLLING on Sunday 23:50 UTC
            clock.now = _utc_ts(2026, 1, 11, 23, 50)
            await bridge.tick()
            self.assertEqual(runner.state, POLLING)
            self.assertEqual(hub.calls.count("reboot"), 0)

            # Next poll lands after UTC midnight: Monday 00:10 UTC -> triggers reboot once
            clock.now = _utc_ts(2026, 1, 12, 0, 10)
            await bridge.tick()
            self.assertEqual(hub.calls.count("reboot"), 1)

            # Subsequent poll at Monday 02:15 UTC (still within REBOOT_LATE) -> does NOT reboot again
            clock.now = _utc_ts(2026, 1, 12, 2, 15)
            await bridge.tick()
            self.assertEqual(hub.calls.count("reboot"), 1)

        asyncio.run(run())

    def test_persists_reboot_key_before_calling_reboot_so_failure_does_not_loop(self):
        cfg = config(
            SENSOR_BRIDGE_POLL_SECONDS="300",
            SENSOR_BRIDGE_REBOOT_CRON="0 3 * * 0",
        )
        db = open_db(":memory:")
        queue = Queue(db)
        detector = ChangeDetector(db, cfg.heartbeat_seconds)
        hub = FakeHub(hub_id=HUB_ID, children=[child(1)])
        runner = HubRunner(HOST_A, hub, detector, queue, cfg)
        clock = Clock()
        delivery = Delivery(queue, FakePoster(), cfg.bridge_id, cfg.max_batch, run_inline)
        bridge = Bridge([runner], delivery, queue, clock)

        planned_ts = int(_utc_ts(2026, 1, 11, 3, 0))
        planned_minute = str(planned_ts // 60)
        seen_persisted_during_reboot = []

        async def failing_reboot():
            seen_persisted_during_reboot.append(detector.get(f"reboot:{runner.hub_key}"))
            raise RuntimeError("hub timed out")

        hub.reboot = failing_reboot

        async def run():
            clock.now = planned_ts - 600
            await bridge.tick()
            self.assertEqual(runner.state, POLLING)

            # First tick after planned time: calls reboot (which fails)
            clock.now = planned_ts + 120
            await bridge.tick()
            self.assertEqual(seen_persisted_during_reboot, [planned_minute], "must persist reboot:{hub_key} before calling client.reboot()")

            # Next ticks after recovery: must NOT retry the failed reboot in the same week
            clock.now = planned_ts + 600
            await bridge.tick()
            clock.now = planned_ts + 1200
            await bridge.tick()
            self.assertEqual(len(seen_persisted_during_reboot), 1, "failed reboot must not crash-loop")

        asyncio.run(run())

    def test_tracks_hub_across_ip_move_without_double_reboot(self):
        cfg = config(
            SENSOR_BRIDGE_POLL_SECONDS="300",
            SENSOR_BRIDGE_REBOOT_CRON="0 3 * * 0",
        )
        db = open_db(":memory:")
        queue = Queue(db)
        detector = ChangeDetector(db, cfg.heartbeat_seconds)
        planned_ts = int(_utc_ts(2026, 1, 11, 3, 0))
        clock = Clock()

        # Hub at HOST_A reboots on Sunday 03:02 UTC
        hub_a = FakeHub(hub_id=HUB_ID, children=[child(1)])
        runner_a = HubRunner(HOST_A, hub_a, detector, queue, cfg)
        bridge_a = Bridge([runner_a], Delivery(queue, FakePoster(), cfg.bridge_id, cfg.max_batch, run_inline), queue, clock)

        # Same physical hub (same hub_id) appears later at HOST_B on Sunday 04:00 UTC (within REBOOT_LATE)
        hub_b = FakeHub(hub_id=HUB_ID, children=[child(1)])
        runner_b = HubRunner(HOST_B, hub_b, detector, queue, cfg)
        bridge_b = Bridge([runner_b], Delivery(queue, FakePoster(), cfg.bridge_id, cfg.max_batch, run_inline), queue, clock)

        async def run():
            clock.now = planned_ts - 300
            await bridge_a.tick()
            clock.now = planned_ts + 120
            await bridge_a.tick()
            self.assertEqual(hub_a.calls.count("reboot"), 1)

            clock.now = planned_ts + 3600
            await bridge_b.tick()
            clock.now = planned_ts + 3900
            await bridge_b.tick()
            self.assertEqual(hub_b.calls.count("reboot"), 0, "same hub moved to a new IP must not reboot a second time in the same week")

        asyncio.run(run())

    def test_legacy_post_seconds_env_var_is_ignored(self):
        c = load(env(SENSOR_BRIDGE_POST_SECONDS="ten"))
        self.assertEqual(c.poll_seconds, 300)
        self.assertFalse(hasattr(c, "post_seconds"))
