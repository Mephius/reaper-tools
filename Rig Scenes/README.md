# Rig Scenes

Scene switching for multi-track rigs in REAPER, like the scenes or snapshots of a hardware modeler, but across a whole folder of tracks and any plugins on them.

A rig is a folder track with the Rig Scenes plugin on it, plus every track inside that folder. Each of its 8 scenes stores:

- every parameter of every plugin in the rig,
- each plugin's on/off state,
- each track's volume and mute.

Switch scenes by clicking, with a MIDI footswitch, or by automating the Scene parameter.

## Requirements

- REAPER 7. Tested on REAPER 7.86 on macOS; Windows and Linux should work but have not been tested yet.
- Two files that work together:
  - `rig_scenes.jsfx`: the plugin with the scene buttons.
  - `rig_scenes_engine.lua`: a background script that does the switching. A JSFX cannot reach plugins on other tracks, so the plugin asks the script to do it.

## Install

**With ReaPack** (recommended): import the repository as described in the [main README](../README.md#install-with-reapack), then install **Rig Scenes** from **Browse packages**. Both files are installed.

**Manually**: copy `rig_scenes_engine.lua` into REAPER's `Scripts` folder and load it with **Actions > Show action list > New action > Load ReaScript**. Copy `rig_scenes.jsfx` into REAPER's `Effects` folder.

## Use

1. Add **JS: Rig Scenes** to the FX chain of the rig's folder (parent) track. Put it directly in the chain, not inside a container.
2. Run the action **rig_scenes_engine.lua** from the Action list. It keeps running in the background; run it again to stop it. The plugin shows "engine running" while it works, and its controls are disabled while the engine is off.
3. Dial in a sound and click **SAVE** to store it in the active scene.
4. Click a scene to switch to it. Right-click a scene to save the current sound into it, rename it, clear it, or assign a footswitch to it.

To start the engine with REAPER, add it to `Scripts/__startup.lua`. Copy its command ID in the Action list (right-click the action, **Copy selected action command ID**), then:

```lua
-- Scripts/__startup.lua
reaper.Main_OnCommand(reaper.NamedCommandLookup("_RS0123456789abcdef"), 0) -- your command ID
```

### MIDI footswitches and controllers

1. Right-click a scene and choose **MIDI learn: footswitch for "..."**.
2. Press the button on your controller. REAPER's learn window shows what it received; click **OK**.
3. Repeat for the other scenes, with a different button for each.

CC buttons and notes (pads, keys) both work. Pressing switches to that scene; releasing does nothing. Use momentary buttons: a latching one, which sends "on" and "off" on alternate presses, only switches on every second press.

The buttons control the plugin's parameters **Go to scene 1** to **Go to scene 8**. Clicking a scene also makes its parameter the last touched one, so **Param > Learn** in the plugin window works too. To change an assignment, choose MIDI learn for that scene again; **Remove** in the learn window deletes it.

If nothing arrives, check that the controller's input is enabled in **Preferences > MIDI Inputs**, including for control messages.

The Scene parameter itself holds all 8 scenes in one value, which suits automation. To show its envelope, pick Scene from the track's envelope list: after a click, "last touched parameter" is the scene's Go to parameter. A button learned to it goes to scene 8 when pressed and back to scene 1 when released. If you set one up that way in version 1.0.0, remove that assignment and learn the scenes as above.

### Several rigs

Each rig gets its own Rig Scenes; a project can have up to 64. Rigs must not overlap: a Rig Scenes on a track inside another rig's folder, or two on one track, disables both until one is removed.

### Where scenes are kept

Scenes and their names are stored with the rig's folder track, in the project file. Duplicating the rig's tracks, saving them as a track template, or copying them to another project brings the scenes along, and the copy's scenes point at the copy's own tracks and plugins. Moving the plugin to another track, by dragging or by cut and paste, takes its scenes along too.

### Undo

Saving, clearing and renaming a scene are undo points, and so is every scene switch ("Rig Scenes: recall scene N"). Undoing a switch brings back the previous scene with its sound exactly as it was before the switch, unsaved tweaks included.

When you add or copy a Rig Scenes, the engine registers it ("Rig Scenes: register plugin"). If you undo that, the plugin shows "on hold after undo" until you redo or make any other edit.

## Plugin status messages

| Message | Meaning |
| --- | --- |
| engine running | All good. |
| ENGINE OFF | The engine is not running. Run the action rig_scenes_engine.lua. |
| rigs overlap | Another Rig Scenes sits in this rig's folder or on the same track. Keep one. |
| automation write mode on | A rig track, or the global automation override, is in touch, latch or write mode. Switching is paused so it never writes envelopes. If you pick another scene meanwhile, SAVE is disabled: the sound is still the previous scene's. |
| on hold after undo | The plugin's registration was undone. Redo, or make any edit, to continue. |
| not registered / engine can't use this plugin | The plugin is not directly in a track's FX chain (for example inside a container, in input FX, or on the master track), or the project already has 64. |
| ENGINE ERROR | The engine hit an error. Details are in the ReaScript console; it retries every few seconds. |

## Limits

- 8 scenes per rig, up to 64 rigs per project.
- Only the active project tab is followed.
- Only what a plugin exposes as parameters is recalled. Plugin state that is not a parameter, such as a loaded IR or sample file, is not part of a scene.
- An offline or missing plugin is skipped on recall; saving a scene while it is offline keeps the values it had.
- Plugins inside FX containers, input/monitoring FX and sends are not part of scenes.
- Scene changes are polled about 30 times a second, so a switch is not sample-accurate, and automated scene changes are not followed during offline render.

## Tests

The engine has mock-REAPER test suites (Lua 5.4 or newer):

```sh
sh "Rig Scenes/tests/run_tests.sh"
```

## License

[MIT](../LICENSE). Copyright (c) 2026 Max Baryshnikov.
