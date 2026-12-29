# KyleReese REAPER tools

Scripts and effects for [REAPER](https://www.reaper.fm/) by Max Baryshnikov (KyleReese).

- [Rig Scenes](https://github.com/Mephius/reaper-tools/tree/main/Rig%20Scenes): switch between up to 16 scenes across a whole multi-track rig (a folder track and every track inside it): plugin parameters, plugin on/off, track volume and mute.

## Install with ReaPack

1. Install [ReaPack](https://reapack.com/) if you don't have it.
2. In REAPER, choose **Extensions > ReaPack > Import repositories...** and paste:

   ```
   https://github.com/Mephius/reaper-tools/raw/main/index.xml
   ```

3. Choose **Extensions > ReaPack > Browse packages**, find the tool, and install it.

ReaPack also keeps the tools up to date.

## Manual install

Each tool's page says which files go where. In short: scripts (`.lua`) go in REAPER's `Scripts` folder and are loaded with **Actions > Show action list > New action > Load ReaScript**; effects (`.jsfx`) go in REAPER's `Effects` folder. **Options > Show REAPER resource path** opens the folder that holds both.

## License

[MIT](LICENSE)
