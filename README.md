# Skyline Map Exporter for Transport Fever 2

A [Transport Fever 2](https://store.steampowered.com/app/1066780/) script mod that exports your open map (terrain, water, forests, roads, railways, bridges, tunnels, towns, stations, depots, buildings, ground lots and transit lines) as a `.tpf2map` file for [Skyline Map](https://github.com/w43322/skyline-map).

## Installation

Place this folder (`skyline_map_exporter_1`) in your Transport Fever 2 local mods folder:

```
<Steam>\userdata\<SteamUserID>\1066780\local\mods\skyline_map_exporter_1
```

Enable **Skyline Map Exporter (.tpf2map)** in the save's mod list when loading a game.

## Usage

1. Click the **MAP** button on the top toolbar.
2. Click **Export .tpf2map**.
3. Open the generated `map_exports/tpf2_*.tpf2map` file in Skyline Map.
4. Diagnostics are written to `userdata/<SteamUserID>/1066780/local/crash_dump/stdout.txt`.
