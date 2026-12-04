# Extended Wreck Info

A [Beyond All Reason](https://www.beyondallreason.info/) widget that tells you which wrecks are worth resurrecting. A resurrected unit gets its experience back, so a max-rank wreck comes back as a max-rank unit.

- **Rank chevrons over wrecks**, the same ones the built-in Rank Icons widget puts over units. They're sized in the world, so they shrink as you zoom out, but never below a few pixels, and they follow the Rank Icons scale setting. A cut-off hides chevrons below the rank you care about.
- **More info when you hover a wreck.** The info panel (bottom left) normally shows only a wreck's metal. This adds:
  - the unit's rank and XP
  - what resurrecting costs: energy, any metal to restore a partly reclaimed wreck, and the total build power needed
  - what it keeps if resurrected: extra health and fire rate (and extra range for the Gunslinger)

Example, for a unit that died with 0.50 XP:

```
Rank  10 / 16     XP  0.50
Resurrect  450 E   1.4k BP
Rezzed  +83% health   +42% fire rate
```

Only resurrectable wrecks of units and attacking structures (turrets, artillery, silos, ...) get anything. Debris (heaps) and wrecks of structures that don't attack (mexes, energy, factories, radars, walls, nano towers, shields, anti-nukes, ...) show nothing.

**Whose wrecks:** your own and your allies'. Widgets can't read enemy units' experience, so enemy wrecks are never marked. When spectating with full view, or after the game ends, every wreck is marked.

**How it knows:** BAR stores a dead unit's experience on its wreck, but players can't read that value (the engine gives death wrecks no allyteam). So while you play, the widget records the experience of units as they die and matches each new wreck to the death of the same unit type nearby. Wrecks from before the widget loaded (for example after a mid-game `/luaui reload`) aren't marked.

## Install

Copy `gui_extended_wreck_info.lua` into your BAR data folder:

```
<BAR data>/LuaUI/Widgets/gui_extended_wreck_info/gui_extended_wreck_info.lua
```

Then enable **Extended Wreck Info** in the widget list (or run `/luaui reload` in game).

## Options

Under **Settings → Plugin → Extended Wreck Info**, saved between games:

| Option | Range | Default | Effect |
|---|---|---|---|
| Minimum rank | 2–16 | 2 | Lowest rank that gets a chevron. 2 shows every chevron, 16 only max-rank units. The info panel lines show for every rank. |

The same setting is available as a chat command, which keeps the slider in sync:

```
/wreckinfo_min 8     -- only chevrons of rank 8 and up
/wreckinfo_min       -- print the current setting
```

## License

GNU GPL v2 or later. See [LICENSE](LICENSE).
