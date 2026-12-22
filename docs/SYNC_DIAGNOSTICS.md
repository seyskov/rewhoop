# Local sync diagnostics

Your data → Storage → Background sync check starts an explicit diagnostic session
for at most 24 hours. It is off by default. Stop cancels collection immediately;
the saved deadline is cleared before a successful stop is reported. A failure
to save that choice is visible and offers Retry disabling collection.

The report is a separate local JSON file, not an issue-report archive. It never
copies the general log, physiological measurements, raw packets, serial/address,
profile, API credentials, device/install ID or the whole offloadSnapshot map.
Strict allow-lists are applied before retaining snapshots and again on reload.
Sharing is a separate user action. There is no upload in this module.

## What a snapshot means

| Field | Meaning |
|---|---|
| observed_at_ms | Wall-clock time of the technical observation |
| lifecycle | Foreground/background observation; not an OS wake guarantee |
| connection | Connection state at observation time |
| window_seconds | Completed-second window, normally 900 seconds |
| decoded_rows / distinct_seconds | Durable primary-device substrate rows / represented seconds in that window |
| internal_gap_count | Missing-second runs strictly between represented seconds |
| max_internal_gap_seconds | Largest internal gap; null with fewer than two represented seconds |
| latest_age_seconds | Age of the latest nonfuture durable primary-device row, even outside the window; null if absent |
| future_rows | Rows with a timestamp after the observation |
| offload counters | Selected frame/chunk/error counts; connection/task resets can reset them |

Window bounds are `[floor(now/1000)-window_seconds, floor(now/1000))` in epoch
seconds. SQLite queries read only timestamp/count columns using the primary
device index and a single consistent statement. They do not read HR values.
Unknown/missing DB state produces a fixed error, not invented zero coverage.
No leading or trailing seconds are imputed, and no health-quality score is made.

## Sampling and lifecycle

The normal Dart timer requests one snapshot per minute. It creates no wake lock,
scan, Bluetooth command or independent wake mechanism. If the OS suspends the
process, collection may pause. Therefore absence of observations is not by itself
proof that the strap or persistence failed. Foreground return can perform the
existing catch-up; inspect observations taken before that return separately.
Lifecycle events become durable with the next snapshot or Stop.

The file retains up to 24 hours, 1440 snapshots and 256 lifecycle events, with a
2 MiB reload limit. Writes replace an atomic `.tmp` file. Enabled state in an
existing JSON is never consent: a separate acknowledged preference deadline owns
resumption. A monotonic one-shot timer bounds each live session; an invalid,
expired or more-than-one-day future saved grant does not resume collection.

Reset all data disposes any existing session, waits for outstanding sampling/I/O,
then removes JSON and `.tmp` from external storage and Documents fallback before
the database wipe. Old retained UI references cannot resume that disposed session.
Cleanup failures are reported. SQLite backups do not include this JSON.

Android file: the app's external files directory, `rewhoop_sync_diagnostics.json`.
iOS/fallback: the app's Documents directory with the same basename.
These files contain technical timing/counts and still belong to the user; they
are not CI fixtures or repository assets.

## Hardware acceptance

Check background, screen-off, connection loss and foreground return separately.
A USB-charging screen-off test does not establish overnight Doze behavior.
A live process/foreground service is not proof of new durable records. The
official WHOOP companion service may reconnect independently; exclusive use must
be observed or treated as unproven. An empty history query is not full history.
No factory reset, unpairing, force-trim or firmware operation is required here.
