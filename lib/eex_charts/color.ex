defmodule EexCharts.Color do
  @moduledoc """
  Color helpers for gradient shading (port of ApexCharts' shadeColor).

  Hex colors are shaded server-side by blending their channels. Colors we
  cannot inspect — `var(--color-primary)` and friends under the `:daisy`
  theme — are shaded by handing the browser a `color-mix()` expression
  instead, which is the same blend evaluated at paint time.
  """

  @doc """
  Shades a color. Positive `percent` (0..1) blends toward white, negative
  toward black.

  A `#rgb`/`#rrggbb` input is blended here and returned as hex. Any other CSS
  color (including `var(…)`) returns a `color-mix()` expression, so the blend
  survives a color whose value only the browser knows.
  """
  def shade(color, percent) when is_binary(color) do
    if hex?(color), do: shade_hex(color, percent), else: shade_mix(color, percent)
  end

  defp shade_hex(hex, percent) do
    {r, g, b} = parse(hex)
    target = if percent < 0, do: 0, else: 255
    p = abs(percent)

    [r, g, b]
    |> Enum.map(fn c -> round((target - c) * p) + c end)
    |> then(fn [r, g, b] ->
      "#" <> to_hex(r) <> to_hex(g) <> to_hex(b)
    end)
  end

  defp shade_mix(color, percent) do
    # oklab keeps the mix perceptually even, which matters for the OKLCH
    # colors daisyUI themes are authored in. The hex path clamps out-of-range
    # channels; color-mix() needs the percentage clamped for the same reason
    # (treemap shade intensities can exceed 1).
    toward = if percent < 0, do: "#000", else: "#fff"
    pct = percent |> abs() |> Kernel.*(100) |> round() |> min(100)

    "color-mix(in oklab, #{toward} #{pct}%, #{color})"
  end

  @doc """
  Resolves every `var(--name, fallback)` in a CSS value to its fallback
  literal, innermost first, so nested fallbacks collapse fully. A `var()`
  without a fallback has no server-side value and is left untouched.

  Static rasterizers (resvg, and therefore Typst) have no CSS custom
  properties and render `var(…)` as black — ignoring the fallback — so
  static output must resolve these before the rasterizer sees them.
  """
  def resolve_vars(value) when is_binary(value),
    do: resolve_vars(value, EexCharts.Limits.var_depth())

  # Each pass resolves the innermost level; past the depth limit the value
  # is returned as it stands rather than re-scanned once per level.
  defp resolve_vars(value, 0), do: value

  defp resolve_vars(value, passes) do
    resolved = Regex.replace(~r/var\(\s*--[\w-]+\s*,\s*([^()]*[^()\s])\s*\)/, value, "\\1")
    if resolved == value, do: value, else: resolve_vars(resolved, passes - 1)
  end

  @doc """
  Returns `fg`, unless it is practically invisible on `bg` (WCAG contrast
  below `floor`, default 1.5:1), in which case white or dark grey is
  returned, whichever reads better on `bg`.

  ApexCharts pairs some defaults that vanish in its own dark theme: white
  data-label text on palette4's light green, and `foreColor` annotation text
  on the white label box. This only steps in for those near-invisible pairs,
  so every legible default keeps its ApexCharts colour. Colours we cannot
  inspect (`var(…)`, named colours) are returned unchanged.
  """
  def legible(fg, bg, floor \\ 1.5)

  def legible("#" <> _ = fg, "#" <> _ = bg, floor) do
    if contrast(fg, bg) >= floor do
      fg
    else
      Enum.max_by(["#ffffff", "#373d3f"], &contrast(&1, bg))
    end
  end

  def legible(fg, _bg, _floor), do: fg

  @doc "WCAG 2 contrast ratio between two hex colours (1.0 - 21.0)."
  def contrast(a, b) do
    {hi, lo} = [luminance(a), luminance(b)] |> Enum.min_max() |> then(fn {l, h} -> {h, l} end)
    (hi + 0.05) / (lo + 0.05)
  end

  defp luminance(hex) do
    {r, g, b} = parse(hex)

    [r, g, b]
    |> Enum.map(fn c ->
      c = c / 255
      if c <= 0.03928, do: c / 12.92, else: :math.pow((c + 0.055) / 1.055, 2.4)
    end)
    |> then(fn [r, g, b] -> 0.2126 * r + 0.7152 * g + 0.0722 * b end)
  end

  # Only a well-formed `#rgb` / `#rrggbb` is blended here; anything else,
  # including a malformed hex such as `#ggg`, goes to color-mix().
  defp hex?(color), do: Regex.match?(~r/\A#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})\z/, color)

  @doc """
  Parses `#rgb` or `#rrggbb` into `{r, g, b}`. Anything else, malformed hex
  included, returns the fallback gray `{55, 61, 63}`.
  """
  def parse(color) when is_binary(color) do
    if hex?(color), do: parse_hex(color), else: {55, 61, 63}
  end

  def parse(_), do: {55, 61, 63}

  defp parse_hex("#" <> hex) when byte_size(hex) == 3 do
    <<r::binary-1, g::binary-1, b::binary-1>> = hex
    {String.to_integer(r <> r, 16), String.to_integer(g <> g, 16), String.to_integer(b <> b, 16)}
  end

  defp parse_hex("#" <> hex) do
    <<r::binary-2, g::binary-2, b::binary-2>> = hex
    {String.to_integer(r, 16), String.to_integer(g, 16), String.to_integer(b, 16)}
  end

  defp to_hex(c) do
    c |> max(0) |> min(255) |> Integer.to_string(16) |> String.pad_leading(2, "0")
  end
end
