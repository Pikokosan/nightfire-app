# Script workspace

> Moved from the firmware repo (Nightfire-combined) on 2026-11-25. Paths
> such as `main/` and `scripts/`, and any doc not in this repo's `docs/`, are in
> that repo, a sibling folder: `../Nightfire-combined/Nightfire-combined`.

The Scripts view imports COBRA-style UTF-8 CSV files into the app and checks them
against radio discovery and continuity snapshots. It does not upload, arm or run
scripts. The radio's diagnostic command allowlist is unchanged.

Use **Load script** to select a file with the platform file picker. Canceling
keeps the current script. A failed import clears the previous document/report so
an earlier successful check cannot be mistaken for the new file.

## Saved shows

Loading a file that has at least one cue event keeps a copy of it in the app. **Saved
shows** lists the copies, newest first; tap one to load it. A file with the same name
replaces the earlier copy. The bin icon deletes a copy, never the original file.

The show that was open when the app closed is loaded again at the next start, with a note
saying when the copy was saved. If the file was edited since, load it again. **Unload**
stops it from coming back but keeps the copy.

Only the script is saved. What was sent to modules, continuity readings and the armed
state are not, so after a restart send the script and run the checklist again. The
built-in demo show is not saved. Copies are in the app's private storage on Android and in
`%APPDATA%\Nightfire\saved_shows` on Windows; uninstalling the Android app deletes them.

The collapsed **How script checks work** section contains the channel mapping,
saved-reading guidance, and local import limitations. When disconnected, a single
offline card provides the shortcut back to the radio connection.

**Control layout preview** shows Script and Manual fire layouts. Start, Pause,
Stop, and Fire are disabled visual placeholders. Switching layouts is local UI
state only; this widget has no transport or command callbacks.

The Manual fire preview includes a group selector and a read-only cue overview.
All discovered modules in that group are shown, including duplicate groups and
modules not seen in the latest scan. Tiles reuse the module view's fixed size,
continuity colors and measurement details. Saved snapshots remain visible when
offline, with measurement warnings and missing readings identified. **Open module
view** navigates to that group for discovery and continuity checks. Cue tiles do
not select outputs or send commands; Fire remains disabled. Selecting a tile
and pressing **Preview cue** blinks that tile three times, then retains its outline
and a **Last preview** label. A new preview replaces the old marker. Reduced-motion
settings skip blinking and show the marker immediately. This is local visual
feedback and does not indicate a firing command or acknowledgement.

**Open offline simulation** opens a separate dialog containing four invented demo
cues. Its simulated arm switch enables **Simulate fire** only after a demo cue
is selected. Pressing it blinks and labels that dummy cue; selecting another and
pressing again moves the marker. Disarming disables the simulated action. Closing
the dialog cancels its timers and resets state; reopening starts disarmed. This
widget has no radio/session imports, real module data, or output callbacks.
Within the dialog, **Simulator settings → Simulated arm source** selects Software
or Hardware arm switch layouts. Hardware is a dummy input controlled inside the
dialog, not a GPIO reading. Changing sources resets simulated arming and cue
selection. The choice lasts only for that dialog session and does not configure
the radio or persist an application-wide arming preference.

## Simulated upload

After importing a script, expand **Simulated upload**. **Use demo modules** is on
by default and invents one matching module per script channel with connected
demo readings. Turn it off to validate against the current discovered snapshots.
Import errors, missing/duplicate groups, and invalid continuity block the demo.
The existing checker provides validation; this panel has no radio transport.

**Demo result** can make all targets succeed, or inject a timeout/rejection into
the first target. **Simulate upload** displays a timer-driven result per matched
module and the number of cue events. It does not encode or transmit events.
**Cancel simulation** marks unfinished targets cancelled. After an injected
failure, select **All succeed** and use **Retry failed simulation** to retry only
the failed demo targets while retaining completed ones. A new simulation resets
all demo results. Replacing/unloading the script disposes timers and results.
Results refer to snapshots captured at start; they never set module script IDs,
change Loaded status, or confirm hardware readiness.

Use **Check connected modules** to run discovery and an all-module continuity
check. Results also update when discovery, continuity or radio connection changes
elsewhere in the app. Loading alone sends no radio queries. Opening the app's
script picker preserves the USB session through its pause/resume cycle, including
selection, cancellation, and picker errors. The exemption ends after the picker
returns and the activity resumes. Ordinary backgrounding outside that picker
cycle disconnects the radio. Physical USB loss or a failed heartbeat still ends
the session normally. If Android aborts a transport during the picker (notably
the emulator's TCP relay when backgrounded), the app makes one reconnect attempt
to the previously connected radio after both result and resume arrive. A recovered
connection starts a fresh session; discover modules and refresh continuity again.
If recovery fails, use **Open radio connection** to reconnect manually.

Tap a finding under **Check results** to open the Modules view. The referenced
module or group is expanded, previous search/status filters are cleared, and
the referenced cue is highlighted. Duplicate groups show all matching modules;
missing hardware is identified instead of selecting an unrelated module.
Use **Show all modules** to clear that focus. Findings without a hardware target
open the module overview.

Open **Timeline preview** to inspect scheduled times without sending commands.
The slider snaps to the closest event time; previous/next buttons move between
distinct timestamps, including simultaneous cues. Each cue shows its current
check status and opens the corresponding module/group when tapped. Large groups
are paged 25 cues at a time. The preview orders timestamps for inspection without
changing the imported script or suppressing out-of-order validation errors.

While a script is loaded, connected cues without an assignment in that script
are orange and labeled **Not in script**. Assignments use group/channel and cue,
so matching by module UID is not required. Unloading the script restores normal
continuity colors. Connected/open/short counts remain hardware counts and stay
visible in each module's header when collapsed.
An orange **Not in script** count follows **Short** in both overall and module
summaries. It counts only connected cues absent from the loaded script, displays
zero when none are unused, and disappears when the script is unloaded.

## Pre-show checklist

The **Checks** tab gives one verdict for the loaded script. The Scripts page
shows the same verdict above the script runner; tap it to open the list.

| Verdict | Meaning |
|---|---|
| **GO** | Every check passed. |
| **GO WITH CAUTION** | Nothing blocks, but something is worth a look. |
| **NO-GO** | At least one check has not passed. |
| **IN PROGRESS** | Modules are armed or a show is under way, so they can't be checked. |

| Check | Blocks | Caution only |
|---|---|---|
| Radio | Not connected, firmware that can't run a show, missed heartbeat | |
| Arm switch | Key lockout, unreadable key, command module fault, unconfirmed STOP | Key on ARM, or the last arm/fire/script operation failed |
| Script | None loaded, errors, no cues, auxiliary/DMX rows | |
| Audio (only with Show audio on) | No audio box, audio file not checked or not on the box, no valid cue delay, radio or module firmware that can't follow music, cues before the music starts or after it ends | A box with no player fitted, weak signal, or the last message was not delivered |
| Modules | A group with no module, or more than one; a module that failed its last check or reports an output fault | |
| Batteries | 20% or less | 50% or less, no reading, or read over 10 minutes ago |
| Signal | | Below -85 dBm, no reading, or the last message was not delivered |
| Continuity | Any script cue not reading Connected, or read over 10 minutes ago | Connected cues the script doesn't use |
| Script on modules | Not sent, changed since, or a module reports a different script | |

**Run checks** scans the modules and reads their continuity, the same as **Check
connected modules**. With Show audio on it also asks the audio box for the file,
which stops anything the box is playing. It does not send the script. Tap a problem to open its
module. The checklist only informs: it sends no arm, fire or upload command, and
a NO-GO does not stop you arming from Scripts or Fire. GO does not replace your
own site and safety checks. The limits are in `lib/controller/show_checklist.dart`.

## Show audio

With **Show audio** on, the show follows music on the audio box instead of the
app's clock, so the cues keep time with the music. The modules follow the box
directly; the app starts and stops the show and shows where the music is.

1. Turn on **Show audio** on the Scripts page.
2. Enter the **audio file**'s name on the box's SD card, such as `Finale.wav`.
   Names other than `001.wav` to `999.wav` need audio-player 0.3.0 or later. The player
   reads the card's names when it starts, so restart it after adding files.
3. **Check file** asks the box whether it has the file and how long it is.
4. **Sound check** plays the file on its own. Modules ignore the box unless a show
   was started that follows it, and a sound check is refused while anything is armed.
5. Set the **cue delay** in milliseconds if the cues and the music are apart for the
   audience. Type it, or use − and + for 10 ms at a time. Positive fires every cue later, negative earlier. Sound takes about
   3 ms per metre to reach the crowd.
6. Send the script, arm, then **Start with music**.

- A script can name its music and cue delay, so only the sound check is left to do:
  see [Music](show_script_format.md#music). The app asks the box for the file as soon
  as the radio is connected and the box has been found. Nothing plays.
- The settings are kept with the saved show, also when the script is loaded again.
- Start first makes sure the box is stopped and has the file, before any module is
  told to start. Anything missing stops it there. It never runs the show without the
  music instead; turn Show audio off for that.
- The show can be stopped but not paused, and it can't start part-way through.
- If the music stops, or the box goes quiet, the modules stop by themselves within
  1.5 seconds and the app sends STOP and DISARM.
- The show is over when the music ends. Modules stop there, so cues due later don't
  fire; they are counted on the Scripts page and in the show log.
- If the app or radio is closed during a sound check, the box plays on to the end of
  the file. **Check file** stops it.

Needs radio firmware usb-master-0.4.7 and field modules on 0.3.3 or later. Demo mode
has a simulated audio box with two silent files, `001.wav` and `002.wav`.

## Format

What every field means, with a ready-to-load example, is in
[show_script_format.md](show_script_format.md).

This follows `load_cobra_script` and `parse_script_time_ms` in `main/master_main.py`:
script channel maps to module group, not module UID. Cues start at 1.

```csv
#Trigger Channel,#Trigger Button,#Script Name
1,1,Example show
#Event Time,#Channel,#Cue,#Description
00:00.000,1,9,First example
00:01.000,1,10,"Description, with comma"
END
```

Trigger metadata is optional. The event header and its first four columns are
required. Additional columns are preserved in the file but are not interpreted.
Quoted commas, quoted newlines, escaped double quotes, CRLF and a UTF-8 BOM are
supported. Times accept seconds, `MM:SS.mmm`, or `HH:MM:SS.mmm`, optionally ending
in `s`. Fraction precision is at most three digits and time must fit unsigned
32-bit milliseconds. Negative or invalid times are errors, not zero-time events.

The checker reports malformed rows, out-of-order events, repeated channel/cue
assignments and data after END. It does not silently sort or repair a script.
Rows with both channel and cue blank are counted as unsupported auxiliary/DMX
rows and produce a warning. Missing just one field is an error. Files are limited
to 1 MiB and 10,000 valid cue events. Events are paged 25 at a time and findings
are paged 50 at a time. Saved continuity readings do not expire automatically;
each checked event shows its measurement timestamp. Refresh explicitly to obtain
new readings.

## Hardware checks

- Radio must be connected. Saved data cannot pass an offline check.
- Each referenced channel must match exactly one module seen in the latest scan.
  Missing groups, groups not seen in the scan and duplicate groups are errors.
- Cue numbers must fit that module's reported cue count.
- Continuity must have a valid saved measurement; future-dated, failed,
  unmeasured or faulted snapshots cannot pass. Elapsed time alone does not turn
  a reading into an error or remove a module.
- Open, short, invalid and uncalibrated raw readings are errors for referenced cues.
- Connected cues in saved snapshots that are not referenced by the script are
  reported as warnings. These warnings do not imply current continuity.

Results describe snapshots. Even an error-free result is not remote arm
confirmation, authorization to fire or validation of timing execution, audio/DMX,
script upload capacity or firmware compatibility.

File import uses Flutter's `file_selector` plugin:
https://pub.dev/packages/file_selector . Windows/iOS/macOS file selection is wired
through the plugin but has not been device-tested here. macOS includes the
read-only user-selected-file entitlement; the radio transports remain Android-only.

## Validation

The Android tablet emulator completed native CSV selection, discovery and
continuity against the real radio through the local development relay. The example
reported group 1 cue 15 as shorted, plus four connected cues unused by the script.
Saved readings now remain available beyond 30 seconds. Eighty-eight Flutter tests pass,
including CSV edge cases, offline/ambiguous hardware checks, saved readings older
than 30 seconds and two hours, import cancellation/failure, changing
findings and concurrent heartbeat/query writes on the relay.
