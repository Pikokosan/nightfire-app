# UI Backlog

> Moved from the firmware repo (Nightfire-combined) on 2026-11-25. Paths
> such as `main/` and `scripts/`, and any doc not in this repo's `docs/`, are in
> that repo, a sibling folder: `../Nightfire-combined/Nightfire-combined`.

## Battery settings

Done in the controller's Settings tab (pack type and display calibration per firmware target, saved on the device). Still open: writing calibration into module firmware so resistance readings use it too.

- Add a master Settings screen for module battery configuration.
- Include pack type selection, starting with 2S and future higher-voltage packs.
- Include ADC divider calibration so displayed module voltage can match a meter.
- Keep calibration per module type or firmware target so dummy and field builds can use different hardware safely.

## Refactor follow-up order

1. Module state model
2. Script-fire UI state
3. Shared module firmware helpers (done: `module_link.py`, `module_script.py`, `module_lcd.py`)
4. Bench regression scripts
