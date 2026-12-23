# Updating firmware (OTA)

How to update the radio, field modules and audio box from the Nightfire controller
app, on Android or Windows.

- **Radio:** updated through its own USB connection.
- **Field modules:** updated over the air (OTA), through the radio.
- **Audio box:** updated over the air too, once the app is version 0.7.0 or later.

## Before you start

- Update between shows, never before a show you have no time to test.
- **Disconnect all igniters**, turn the ARM key to SAFE and disarm every module. The app
  refuses to update while it has a module armed or a show running.
- Charge the module batteries, and the tablet: the radio uses its USB port. Keep modules
  close to the radio.
- Install the newest controller app first. The newest packages need version 0.7.0 or later.

## 1. Get the firmware file

Download the newest `.nfw` file from the
[firmware releases](https://github.com/Pikokosan/Nightfire-combined/releases) to the
tablet or PC. One file holds the firmware for every board. Packages aren't signed, so
only use one from there or one you built yourself.

## 2. Open it

1. Plug in the radio and wait for **Radio connected**.
2. Turn the modules on. On **Modules**, press **Discover modules**.
3. On **Firmware**, press **Open package** and choose the `.nfw` file.

The app lists the version for each board next to what is installed. Nothing is installed
yet.

## 3. Update the radio

1. Under **Radio bridge**, press **Install on radio**.
2. Leave the radio plugged in and the app in front. The radio restarts and the app
   reconnects by itself.
3. Check for **Radio updated**. If the app says the radio did not reconnect, connect it
   on the **Radio** page: it keeps the new firmware once the app connects.

Its network, channel and LED settings are kept. If the new firmware can't connect to the
app, the radio goes back to the old one the next time it powers up.

## 4. Update the field modules (OTA)

1. Press **Discover modules** again if the list under **Field modules** is empty.
2. Modules on another version are already ticked. Update one first, and the rest once it
   works.
3. Press **Update module(s)**. Keep the app in front and leave the modules on until each
   one says **Updated** or **Installed**.

A module checks the whole file before replacing its old firmware, then restarts disarmed.
Its group and settings are kept. **Cancel**, a lost signal or a flat battery during the
transfer leaves the old firmware in place. If one says **Failed**, move it closer and try
again.

A restarted module has lost any script it held, so upload the show again.

## 5. Update the audio box (OTA)

1. Stop the music. The box refuses an update while it plays.
2. Under **Audio box**, press **Update audio box**. Press **Discover modules** first if
   it isn't listed.
3. Keep the app in front and leave the box on until it says **Updated** or
   **Installed**.

The box checks the whole file before replacing its old firmware, and its settings are
kept. **Cancel** or a lost signal during the transfer leaves the old firmware in place.
The audio player inside the box (ESP32) is separate and can't be updated from the app.

### With a USB cable instead

For packages older than audio box 0.2.7, or a box that no longer answers:

1. Unplug the radio and plug the audio box into the same device with a USB **data**
   cable.
2. Under **USB install**, press **Scan USB**, then **Read board**. The package's audio
   box files are filled in.
3. Press **Install over USB**, wait for **Installed**, then plug the radio back in.

## If a module doesn't come back

Plug it in with a USB data cable and use **USB install** in the same way, choosing
**Field module**. If it doesn't answer, turn on **Catch the board as it starts** and
follow the prompts. On Android, allow USB access straight away when asked.

## Afterwards

Press **Discover modules** and check the versions, then run the **Checks** page. Test
arming and firing without igniters before the next show.
