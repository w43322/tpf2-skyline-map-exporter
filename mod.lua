function data()
	return {
		info = {
			minorVersion = 1,
			severityAdd = 'NONE',
			severityRemove = 'NONE',
			name = _('Skyline Map Exporter (.tpf2map)'),
			description = _([[
Export your Transport Fever 2 map (terrain, water, roads, railways, bridges, tunnels, stations, depots, towns, industries, buildings and transit lines) as a .tpf2map file for Skyline Map.

Click the "Skyline Map" button in the top toolbar to open the exporter panel and click Export.
Files are saved into this mod's map_exports/ folder (or CUSTOM_OUTPUT_FOLDER if configured).
]]),
			tags = { 'Script Mod', 'Map' },
			authors = {
				{ name = 'skyline-map', role = 'CREATOR' },
			},
		},
	}
end
