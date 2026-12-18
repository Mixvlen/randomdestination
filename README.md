# Random Destination

A mod for *The Binding of Isaac: Repentance+*. It rolls a random final boss at the start of each run, so you don't have to keep arguing with yourself about which path to take.

中文版：[README_zh.md](README_zh.md)

## What it does

Every run, it picks one of these five as your target:

- Mega Satan
- Mother
- The Beast
- The Lamb
- ??? (Blue Baby)

There's also a separate 50% roll for Delirium. The two rolls are independent, so you can hit both in the same run.

Whichever route you roll gets a bit easier:

- **Mother**: all alt-path entrance doors unlock for free
- **Mega Satan**: two Key Pieces are granted when you enter the Chest / Dark Room, and the Golden Gate is always openable (requires the "The Angels Await" achievement)

The mod only rolls the target, shows it to you, and hands out that small bit of help. How you actually play is still up to you. The result is saved.

## How to use

- Press **Enter** (or **A** on a controller) at the start to spin the slot machine. Where it stops is your goal for the run.
- Hold **TAB** anytime to check the current goal.
- Press **R** to restart and reroll. Continuing from a save keeps the original result.

Enter is used instead of Space because Space is "use active item" in the game — pressing it would burn the item you're holding. Controller A goes through the menu confirm action, so it respects your own button mapping.

## Install

The easy way is to subscribe on the Steam Workshop:
https://steamcommunity.com/sharedfiles/filedetails/?id=3821352494

Manual install works too: drop the whole `randomdestination` folder (with `main.lua`, `metadata.xml`, and `resources/`) into:

```
Documents\My Games\Binding of Isaac Repentance+\mods\
```

Then launch the game and enable it in the Mods menu.

## About the code

It's a single `main.lua`, and the comments record a fair number of things I tripped over while making it. The important one: loading a `.anm2` or image that isn't there won't throw a catchable Lua error — it crashes the engine outright and leaves nothing in the log, and `pcall` won't save you. So don't delete files out of `resources/` one by one. Fonts are the exception; those can be probed safely.

If you've ever had "pressing A does nothing" or "the goal stays on screen without me holding TAB" on a controller, the comments explain how the input slots shifted across a few game updates — worth a look before you touch that part.
