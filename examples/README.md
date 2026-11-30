# Example profiles

These files show the shapes of Monitor Tools configuration. None of them is a ready-to-use configuration for your hardware.

| File | Format | What it shows |
|---|---|---|
| `schema-2-placeholder-ids.json` | Schema 2 (current) | The format setup writes today: `computers`, `monitors`, whole-screen and partial profiles, a brightness/volume scene, and `hotkeys`. |
| `one-monitor.json` | Legacy, position-keyed | `this-pc` and `other-pc` for one monitor. |
| `two-monitors.json` | Legacy, position-keyed | The same profiles with `left` and `right`. |
| `three-monitors.json` | Legacy, position-keyed | Three positions. |
| `four-monitors.json` | Legacy, position-keyed | Four positions. |

## Legacy position-keyed files

The four numbered `*-monitors.json` files are the original format. They name monitors by position (`left`, `center`, `right`, numeric indexes, or `position-N`). Position keys depend on the current Windows desktop arrangement: rearranging monitors, changing the primary display, or reconnecting a cable can change which physical screen a key refers to. These files remain valid and readable, but new setup does not write them.

## The schema-2 file

`schema-2-placeholder-ids.json` binds each assignment to a stable monitor ID of the form `id-` followed by 20 hexadecimal digits. The IDs in the file are placeholders and match no real monitor. Replace every one with an ID from your own inventory:

```powershell
.\Switch-MonitorInput.ps1 -List -PassThru
```

Use the `StableId` of each monitor in the output. Setup can also discover monitors and write this format for you. See [profiles and monitor identity](../docs/CONFIGURATION.md) for the full schema.

In the example:

- `computers` gives friendly names to the `this-pc` and `other-pc` profiles.
- `monitors` holds a label and calibration record per ID.
- `this-pc` and `other-pc` assign an input to every monitor.
- `right-to-laptop` is a partial profile: monitors it does not name are left unchanged.
- `evening` is a scene. An assignment may combine `input`, `brightness`, and `volume` (integer percentages, 0 to 100), or hold only some of them. Brightness and volume work only on monitors that report those controls.
- `hotkeys` maps profile names to key combinations that the tray app registers.

## Input codes must be verified per monitor

The input names and codes in these files (`displayport1`, `hdmi1`, `0x05`, and so on) are examples. Monitors from different vendors, and even different ports on one monitor, can report DDC/CI input codes that differ from the standard. Use the setup calibration or a profile test to switch each monitor and confirm visually that the intended input appears before relying on a profile. A command the monitor accepts is not proof that the picture changed.
