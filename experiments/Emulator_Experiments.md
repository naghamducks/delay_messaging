# ReachOut — Controlled emulator experiments

This document accompanies `ReachOut-Results.tar.gz`, the experimental evidence for the quantitative validation in the SoftwareX manuscript.

## Environment and software

The experiments were conducted on 19 December 2026 using four KVM-accelerated Android API 35 (x86_64) emulators on a Google Cloud VM (Ubuntu 22.04, 4 vCPUs, 16 GB RAM). The compiled ReachOut application ran over the emulated Android BLE/GATT stack. Bash, Android Debug Bridge (ADB), and Python 3 were used for automation and analysis.

The quantitative experiments were conducted using a development build preceding v1.1.0, with subsequent multi-hop regression tests confirming functionality in the official release.

## Archive contents

Extract the archive:

```bash
tar -xzf ReachOut-Results.tar.gz
cd test3_experiments
```

| Scenario | Messages | Final campaign directory |
| --- | ---: | --- |
| Direct A–B | 100 | `AB/experiment_20261219_072541` |
| Direct A–C | 100 | `AC/experiment_20261219_073406` |
| Two-hop A–B–C | 100 | `relay_20261219_075228` |
| Three-hop A–B–C–D | 100 | `relay4_20261219_081737` |

The archive contains timestamped phone logs, transmission CSV files, clock-offset samples, scenario summaries and relay contact-event records. The earlier relay directories (`relay_20261219_074327` and `relay_20261219_074456`) are preliminary attempts, retained for transparency and excluded from the reported 400-message evaluation.

## Reproduction procedure

1. Start the required emulators (A: `emulator-5554`, B: `emulator-5556`, C: `emulator-5558`, D: `emulator-5560`). Install the tested APK, choose unique display names, verify distinct generated node IDs, enable Bluetooth, grant application permissions and establish peer identities through HELLO exchanges. Enable relaying on the designated intermediate nodes only.
2. Keep ReachOut in the foreground. On A, open the conversation with the intended destination and display the keyboard. Adapt the device serials, output paths and screen coordinates in the scripts if necessary (the original display was 320 × 640 pixels).
3. For the direct scenarios, establish the direct connection and isolate other nodes. Use `bash AC/test_AC_100.sh` for A–C. For A–B, copy this script and change its receiver serial from `emulator-5558` to `emulator-5556`; the receiver log is named `phone_C.log` in the available script.
4. For two-hop communication, reset the application processes before the campaign, isolate A, and establish B–C contact to initialize PRoPHET predictabilities. Isolate B and C, prepare A's conversation with C, then run `bash test_relay_v3.sh`.
5. For three-hop communication, run `bash test_relay4_v3.sh`. This script initializes the routing histories through successive C–D and B–C contacts with A isolated, then prompts the operator to prepare A's conversation with D.

The direct scripts generate 100 unique ordinary text messages at approximately two-second intervals. The relay scripts generate ten batches of ten messages. Bluetooth is selectively enabled and disabled to enforce successive pairwise contacts and prevent direct source-to-destination delivery. Each relay phase waits for the expected receptions or a 60-second timeout. Routing histories are established through actual HELLO encounters rather than manually assigning predictabilities. Applications are not restarted between measured batches.

## Interpretation of logs

Use generated message IDs and the destination delivery callbacks to determine unique application-level deliveries. Intermediate receptions identify relay progress. Distinguish reception within the scheduled contact phase from eventual delivery by the end of the campaign, including recovery at later encounters.

For latency, estimate each emulator's clock offset relative to the host using the mean offset of the five lowest-round-trip-time samples from twenty measurements, collected both before and after the campaign. Average the two offset estimates per device and correct the difference between the message creation timestamp and the destination delivery timestamp.

Logged application-level message send calls measure replication overhead relative to the minimum required message-hop count; they do not count individual BLE frames or bytes. Contact establishment is estimated from observed Bluetooth activation to usable application-level HELLO exchange, not isolated radio discovery latency.

These controlled emulator tests complement the physical-device functional validation. They are not measurements of real-world BLE range, battery consumption, or radio throughput.
