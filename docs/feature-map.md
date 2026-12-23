# Macros Studio appearance

Control owns the shared `display.mode`, `display.palette` and `display.biome` settings. Studio projects these values from the daemon on launch, config changes and reconnect. Standalone launches can use the last saved display settings.

| Surface | Visible result |
| --- | --- |
| Window, rail, header | Fun uses pixel corners and monospaced labels. Boring uses rounded controls and system typography. Paper Light uses Aqua. |
| Macros | Trigger badges, gesture and action menus, editable fields and buttons inherit the palette. When Accessibility or Input Monitoring is missing (or Input Monitoring needs an app restart), a themed banner appears at the top with `Allow` / `Relaunch` and `Settings` actions routed through `macros.request_permission` and `macros.relaunch`. |
| Keypad | Device state, preset and access indicators use the selected colors. Reset UwU Defaults calls `macros.reset_wooting` to restore Speak, Tab and Enter while preserving other macro IDs. Permission rows expose `Allow` / `Relaunch` / `Settings` (with a one-click `Relaunch` action when macOS 15 caches Input Monitoring denial) routed through `macros.request_permission` and `macros.relaunch`, and live auto-rearm updates the status without restarting. |
| Settings | Theme name and active mode identify the shared selection. Timing sliders use the accent color. |

Unknown Fun biome IDs use Ancient Temple. Unknown Boring palettes use Slate Dark. These visual changes add no macro action or theme setter. The regression test is `swift test --filter BiomeSkinsAndShellEditorTests`.
