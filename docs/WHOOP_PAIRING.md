# ReWhoop: WHOOP discovery and connection

The Android picker scans for nearby WHOOP advertisements and also lists WHOOP
devices already paired with Android or connected to its Bluetooth stack.
Every candidate requires an explicit choice, including a single saved device.
Cancelling does not select a device or resume paused connection attempts.

An Android saved pairing does not prove that the device is nearby, charged,
available to ReWhoop or compatible. A name is only a discovery hint. The existing
GATT/bootstrap validation still decides the actual device family and whether a
connection succeeds. No operating-system bond is removed during discovery or
after unsuccessful connection attempts.

## Manual pairing mode

WHOOP's [Sensor Pairing Guide](https://support.whoop.com/s/article/WHOOP-4-0-iOS-Connectivity-and-Pairing?language=en_US)
covers WHOOP 4.0, 5.0 and MG. For manual pairing, remove the sensor from the wrist,
wait for its green LEDs to turn off, hold it by its sides and repeatedly tap the
top firmly with two fingers until only blue LEDs flash. Keep the sensor near the
phone. Close the official WHOOP app during a ReWhoop connection attempt.

No factory reset, firmware operation, storage clearing or deletion of the existing
WHOOP pairing is part of this flow.

## Connection failures

After five failed gen5 connection handshakes, automatic attempts pause. The
existing Bluetooth pairing stays intact. Discovery and cancelling a picker do
not clear that pause. Explicitly selecting a candidate for another attempt clears
the handshake retry counter. The main screen's explicit sync button or
pull-to-refresh does the same for the selected band; automatic foreground and
background entry points preserve the pause. An independent bond-refusal cooldown
still applies.
An unsuccessful handshake alone does not diagnose an invalid pairing key.

Android radio discovery is unfiltered at the operating-system level so that
name-only WHOOP advertisements can be considered. Unrelated advertisements are
discarded in memory. Apple keeps the service-filtered discovery and the existing
AccessorySetupKit path. Discovered device identifiers are local UI data and are
not sent to an AI provider or included in test fixtures from a user's phone.

## Validation boundary

Synthetic tests cover name-only discovery, cached Android candidates, deduplication,
selection/cancellation, scanner/permission failures, preserved Apple filters,
the handshake pause and its explicit retry. Hardware success must be recorded
separately: seeing a cached candidate is not a successful Bluetooth connection
or a completed history sync. No blood-pressure estimator is introduced here.
