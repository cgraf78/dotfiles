# Reuse the shared terminal palette for common colors. The remaining
# values distinguish Herdr's own surfaces and semantic status indicators.
def rgb:
  if type == "string" and test("^#[0-9a-fA-F]{6}$") then @json
  else error("expected a six-digit RGB terminal color") end;

.colors as $colors
| "#0b2942" as $panel
| "#1d3b53" as $selection
| "#8badc1" as $muted
| {
    panel_bg: $panel,
    active_row_bg: $panel,
    selection_bg: $selection,
    surface0: $panel,
    surface1: $selection,
    surface_dim: "#01111d",
    accent: $colors.ansi[4],
    text: $colors.foreground,
    subtext0: $muted,
    overlay1: $muted,
    mauve: $colors.ansi[5],
    blue: $colors.ansi[4],
    teal: $colors.brights[6],
    green: $colors.ansi[2],
    yellow: "#ffcb6b",
    red: "#ff5370"
  }
| "[theme]\nname = \"catppuccin\"\nauto_switch = false\n\n[theme.custom]\n"
  + (to_entries | map("\(.key) = \(.value | rgb)") | join("\n"))
