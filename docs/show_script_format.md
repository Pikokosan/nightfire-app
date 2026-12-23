# Show script format

A show script is a text file that says which cue fires when. Load it on the
app's **Scripts** page. It follows the COBRA script layout, so a COBRA export
loads as it is.

Two examples, each for one field module (group 1, 24 cues):

- [`examples/bench_show.nfs`](examples/bench_show.nfs): a 62-second show.
- [`examples/positions_show.nfs`](examples/positions_show.nfs): a 35-second show to
  `007.wav` on the audio box, with a [position](#position) and an [angle](#angle) for
  every cue.

`test/example_script_test.dart` checks that both load with no findings.

## File types

| File | Holds |
|---|---|
| `.nfs` | A show script, as described here |
| `.csv` | The same thing under its older name. COBRA exports are `.csv` |
| `.nfsc` | A package: a zip with one `.nfs` and the show's `.wav` music |

The contents of `.nfs` and `.csv` are the same, so a file can be renamed either way. The
Nightfire Script Editor writes all three.

From a package the app reads only the script. The audio box plays the music from its own
SD card, so it has to be copied there: open the package in the Script Editor and save the
music, or rename it to `.zip` and take it out.

## The whole file

```csv
#Trigger Channel,#Trigger Button,#Script Name
1,1,Bench show (24 cues)
#Event Time,#Channel,#Cue,#Description
00:00.000,1,1,Opening salute
00:35.000,1,10,"Pair left, fired with cue 11"
00:35.000,1,11,"Pair right, fired with cue 10"
01:02.000,1,24,Closing salute
END
```

A file has three parts, in this order:

1. **Trigger block** (optional): a header row and one row of values.
2. **Event block** (required): a header row, then one row per cue.
3. **`END`** (optional): stops reading.

Blank rows are skipped anywhere. Any other row whose first cell starts with `#`
is a comment.

## Trigger block

| Field | Means | What the app does with it |
|---|---|---|
| `#Trigger Channel` | COBRA: the remote channel that starts the script | Read but not used |
| `#Trigger Button` | COBRA: the remote button that starts the script | Read but not used |
| `#Script Name` | The show's name | Shown as the script's name. Without it, the file name is used |
| `#AudioBox Filename` | The show's music on the audio box | Turns on **Show audio** with that file. See [Music](#music) |
| `#Cue Delay` | Nightfire only: how long after the music the cues fire, in ms | Sets the **cue delay** under Show audio. Negative is earlier |

The header row must start with `#Trigger Channel`. The row after it holds the
values. Only `#Script Name`, `#AudioBox Filename` and `#Cue Delay` are used, wherever
they are in the header.

### Music

To load a show's music with its script, add the `#AudioBox Filename` column (the
name COBRA uses) with the file's name on the audio box's SD card:

```csv
#Trigger Channel,#Trigger Button,#AudioBox Filename,#Cue Delay,#Script Name
1,1,July Finale.wav,-40,July show
```

- Any `.wav` name works, in capitals or not. Names other than `001.wav` to `999.wav`
  need **audio-player 0.3.0** or later on the audio box's player.
- With a name the box can't play, such as an `.mp3`, the app turns Show audio on and
  warns you, and Start waits until you enter another file or turn Show audio off.
- `#Cue Delay` is optional: whole milliseconds from -30000 to 30000. -40 fires every
  cue 40 ms before its place in the music.
- The script only names the music. The file itself has to be in the main folder of the
  box's SD card (no subfolders): 16-bit stereo, with the time code on the right channel.
- Loading the script again uses the music and delay it gives, even if you had changed
  them in the app. Whatever it leaves out stays as it was in the app.
- Leave the column out, or its value blank, for a show with no music.

## Event block

The header row must start with `#Event Time`. Its second and third cells must
be `Channel` and `Cue` (with or without `#`, in any case). The fourth is the
description column, under any name. After it can come `#Position` and `#Angle`
columns (see [Position](#position) and [Angle](#angle)). Any other columns are
allowed and ignored.

Each row after the header is one cue:

| Field | Means | Allowed values |
|---|---|---|
| **Event Time** | When the cue fires, from the start of the show | See [Times](#times). Must not be earlier than the row above |
| **Channel** | Which module fires it: the module's **group** number | 0–65535. Exactly one discovered field module must have this group |
| **Cue** | Which output on that module | 1–64, and no more than the module's cue count (24 on the bench module) |
| **Description** | A label for people, such as the effect | Any text. Shown in the app; never sent to a module |
| **Position** (optional) | Where the cue is on the site, such as `Left rack` | Any text, or blank. Shown in the app; never sent to a module |
| **Angle** (optional) | How far the cue leans from straight up, in degrees | A number from -90 to 90, or blank. Shown in the app; never sent to a module |

### Times

All of these mean 1 minute 2.5 seconds:

| Written as | Form |
|---|---|
| `62.5` | seconds |
| `01:02.500` | minutes:seconds |
| `00:01:02.500` | hours:minutes:seconds |
| `62.5s` | any form may end in `s` |

- Up to three decimal places (milliseconds). `1.2345` is an error.
- Seconds and minutes after a `:` must be below 60.
- The longest show is about 49.7 days (2³² − 1 ms).
- Negative or unreadable times are errors, never treated as zero.
- In a show that follows an audio box, the time is the position in the
  music, shifted by the cue delay set under **Show audio**.

### Channel is the module's group

A script names modules by group, not by ID, so the same script runs on any
module that has that group. Set a module's group in **Modules**: open the
module, then **Settings**. All modules start in group 1. Before uploading, each
channel in the script must match exactly one discovered field module. A missing
group, or two modules in the same group, stops the upload. The audio box has a
group too, but it is never a script target.

### Description

Put the text in double quotes when it contains a comma, a double quote or a
line break, and write a double quote inside it as `""`:

```csv
00:35.000,1,10,"Pair left, fired with cue 11"
00:36.000,1,12,"The ""big"" one"
```

### Position

Add a `#Position` column to say where each cue is set up, so the crew can find it:

```csv
#Event Time,#Channel,#Cue,#Description,#Position
00:02.000,1,2,Comet,Left
00:02.000,1,3,Comet,Right
00:21.500,1,14,Cake,Front left
```

- It is found by its name (`Position`, with or without `#`, in any case), anywhere after
  the description column. Other columns can sit between them.
- A blank cell, or no column at all, means no position. Scripts without it load as before.
- Quote a position with a comma in it, the same as a description.
- In the Script Editor, each cue picks its position from a list. **Edit positions**
  adds and removes names on that list, which is kept in the editor for every show.
  Taking a name off the list leaves cues that already use it as they are.
- The app shows it on the Scripts page under each cue, after the description in the
  runner's **Next** line and the timeline, and in the show log with each fired cue.

In the controller app, each position in the script gets a **Hold** button in the
script runner. A held position's cues don't fire and the rest of the show goes on.

- Before arming, held cues are left out when you send the script. Release a position
  by tapping it again, then send the script again.
- Once armed or running, the modules drop the held cues at once and confirm it. If one
  can't confirm, the whole show stops. A held position can't be released until the
  modules are disarmed. This needs radio firmware usb-master-0.4.8 and field-module
  0.3.9; with older firmware, use Stop or Disarm.
- Held cues are still live. Cues with no position can't be held.

### Angle

Add an `#Angle` column to say how each cue is aimed, so the crew can set the racks:

```csv
#Event Time,#Channel,#Cue,#Description,#Position,#Angle
00:09.000,1,6,Fan sweep 1 of 5,Left,-40
00:09.500,1,8,Fan sweep 3 of 5,Centre,0
00:10.000,1,10,Fan sweep 5 of 5,Right,40
```

- Degrees from straight up, seen from the audience: `0` is straight up, a negative
  angle leans left and a positive angle leans right. `-90` and `90` are flat.
- Decimals are allowed, and so is a degree sign (`22.5`, `30°`).
- Anything that isn't a number from -90 to 90 is a warning, not an error: the show
  still loads and runs, and the cell is shown as written.
- It is found by its name (`Angle`, with or without `#`, in any case), anywhere after
  the description column, in either order with Position. A blank cell, or no
  column at all, means no angle.
- The app shows it as `Angle: -40°` under each cue on the Scripts page, and after the
  description and position in the runner, the timeline and the show log.

## END

A row whose first cell is `END` (any case) ends the script. Rows after it are
not read, and any that aren't comments are reported as errors, so nothing is
silently ignored.

## Rules the app checks

| Rule | Why |
|---|---|
| Times never go backwards | The app doesn't sort or repair a script; out-of-order rows are errors |
| Each channel + cue pair appears once | An output can only fire once per show |
| Cues at the same time on one module fire together | Upload merges them into one step (cues 10 and 11 above) |
| At most 192 different times per module | The field firmware holds 192 steps. Cues sharing a time count as one |
| At most 10,000 cue rows and 1 MiB | Import limits |
| No rows with blank Channel and Cue | COBRA uses these for DMX/auxiliary events. The app warns on import and refuses to upload while any are present, so delete them first |
| A row with only one of Channel or Cue blank is an error | |
| No cue rows before the event header | Anything there other than the trigger block or comments is an error |

The file must be UTF-8. A byte-order mark and Windows (CRLF) line endings are
fine.

## Before the show

Loading a script sends nothing to the modules. The Scripts page checks it
against the latest discovery and continuity readings: every channel must match
one discovered module, every cue must exist on it, and every cue's last reading
must be **connected**. Open, short and unmeasured cues are errors. Connected
cues the script doesn't use are shown orange as **Not in script**. See
[script_workspace.md](script_workspace.md) for the checks in detail.
