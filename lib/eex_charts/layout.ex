defmodule EexCharts.Layout do
  @moduledoc """
  Computes the cartesian chart geometry: the plot ("grid") rectangle inside
  the SVG after reserving space for title, axis labels and legend, plus the
  value scale and coordinate mapping.

  ApexCharts measures rendered DOM text; server-side we estimate text extents
  from character counts (`text_width/2`).

  Supports a single value scale (the common case) as well as multiple y-axes
  (`cfg.yaxis` as a list), logarithmic y-axes, and numeric/datetime x-axes.
  The primary y-axis scale is always in `scale`; `scales`/`y_axes` carry the
  full per-axis lists.
  """

  alias EexCharts.{Config, FontMetrics, LabelText, Legend, Scale, SVG, TimeScale}

  defstruct w: 600,
            h: 350,
            grid_x: 0,
            grid_y: 0,
            grid_w: 0,
            grid_h: 0,
            n: 0,
            tick_placement: :on,
            horizontal: false,
            scale: nil,
            scales: [],
            bar_origin: nil,
            bar_slot: nil,
            y_axes: [],
            x_scale: nil,
            x_type: :category,
            value_labels: nil,
            legend: nil,
            title_h: 0

  @type t :: %__MODULE__{}

  @doc """
  Builds the layout for a cartesian chart.

    * `names` — series names (for legend sizing)
    * `n` — number of data points / categories
    * `{y_min, y_max}` — raw value range from the data

  This 4-arity form is the single-y-axis, category-x entry point; it delegates
  to `build/5` with one range and no x-value scale.
  """
  def build(cfg, names, n, {y_min, y_max}) do
    build(cfg, names, n, [{y_min, y_max}], nil)
  end

  @doc """
  Builds the layout given a list of per-y-axis `{min, max}` ranges and an
  optional `{x_min, x_max}` range for a numeric/datetime x-axis.
  """
  def build(cfg, names, n, y_ranges, x_range) when is_list(y_ranges) do
    w = dim(cfg.chart.width, 600)
    h = dim(cfg.chart.height, 350)

    horizontal = horizontal?(cfg)

    pad = cfg.grid.padding

    title_h = if cfg.title.text, do: cfg.title.style.font_size + cfg.title.margin + 4, else: 0
    legend = Legend.measure(cfg, names, w, h)

    y_axes = Config.yaxes(cfg)
    svg_dim = if horizontal, do: w, else: h

    # Pair each axis with its range (falling back to the first range/axis when
    # the caller supplied fewer of one than the other).
    scales =
      y_axes
      |> Enum.with_index()
      |> Enum.map(fn {axis, i} ->
        {mn, mx} = Enum.at(y_ranges, i, hd(y_ranges))
        axis_scale(axis, mn, mx, svg_dim)
      end)

    x_font = cfg.xaxis.labels.style.font_size
    categories = cfg.xaxis.categories

    # ── Left / right gutters ────────────────────────────────────────────────
    {left_axes, right_axes} =
      y_axes
      |> Enum.zip(scales)
      |> Enum.with_index()
      |> Enum.split_with(fn {{axis, _s}, _i} -> not axis.opposite end)

    {left_label_w, left_title_w} =
      if horizontal do
        # Horizontal bars: the left gutter shows category labels, not values.
        y_font = hd(y_axes).labels.style.font_size

        w0 =
          if hd(y_axes).labels.show and categories != [] do
            categories
            |> Enum.map(&text_width(to_string(&1), y_font, metrics(cfg, hd(y_axes).labels.style)))
            |> Enum.max(fn -> 0 end)
            |> max(hd(y_axes).labels.min_width)
            |> min(hd(y_axes).labels.max_width)
          else
            0
          end

        {w0, if(hd(y_axes).title.text, do: hd(y_axes).title.style.font_size + 10, else: 0)}
      else
        {axes_label_width(cfg, left_axes), axes_title_width(left_axes)}
      end

    {right_label_w, right_title_w} =
      if horizontal,
        do: {0, 0},
        else: {axes_label_width(cfg, right_axes), axes_title_width(right_axes)}

    x_label_h =
      if cfg.xaxis.labels.show do
        tick_h = if cfg.xaxis.axis_ticks.show, do: cfg.xaxis.axis_ticks.height, else: 0
        tick_h + rotated_label_height(cfg, categories, x_font) + 12
      else
        4
      end

    # An x-axis title sits below the labels, so it eats into the plot height.
    x_label_h =
      if cfg.xaxis.title.text,
        do: x_label_h + cfg.xaxis.title.style.font_size + 10,
        else: x_label_h

    grid_x = pad.left + left_title_w + left_label_w + if(left_label_w > 0, do: 10, else: 0)
    grid_y = pad.top + title_h + 12

    legend_right = if legend.position == :right, do: legend.w, else: 0

    right =
      pad.right + legend_right + right_title_w + right_label_w +
        if(right_label_w > 0, do: 10, else: 0) + end_label_reserve(cfg)

    bottom_legend_h = if legend.position in [:bottom, :top], do: legend.h, else: 0

    {grid_y, bottom} =
      if legend.position == :top do
        {grid_y + bottom_legend_h, pad.bottom + x_label_h}
      else
        {grid_y, pad.bottom + x_label_h + bottom_legend_h}
      end

    grid_w = max(w - grid_x - right, 10)
    grid_h = max(h - grid_y - bottom, 10)

    {grid_x, grid_y, grid_w, grid_h} =
      if Config.sparkline?(cfg),
        do: sparkline_grid(cfg, w, h, title_h),
        else: {grid_x, grid_y, grid_w, grid_h}

    x_scale = build_x_scale(cfg, x_range, grid_w)

    # A timeline (horizontal range bars, `xaxis.type: :datetime`) keeps its
    # categories down the left; the datetime axis is the horizontal value axis.
    {scales, value_labels} =
      if horizontal and cfg.chart.type == :range_bar and cfg.xaxis.type == :datetime,
        do: time_value_scale(cfg, hd(y_ranges), grid_w, scales),
        else: {scales, nil}

    primary = hd(scales)

    # A value x-axis centers its first and last labels on the plot edges, so
    # half of each overflows. ApexCharts reserves that overhang
    # (`additionalPaddingXLabels` → xPadLeft/xPadRight); without it the outer
    # labels are clipped by the SVG viewBox.
    {x_pad_left, x_pad_right} =
      cond do
        Config.sparkline?(cfg) -> {0, 0}
        x_scale -> x_label_overhang(cfg, x_scale)
        value_labels -> time_label_overhang(cfg, primary, value_labels, grid_w)
        true -> category_edge_overhang(cfg, n, horizontal, grid_x, right)
      end

    grid_x = grid_x + x_pad_left
    grid_w = max(grid_w - x_pad_left - x_pad_right, 10)

    {bar_origin, bar_slot} = grouped_slot(cfg, grid_x, grid_w, max(n, 1), length(names))

    %__MODULE__{
      w: w,
      h: h,
      bar_origin: bar_origin,
      bar_slot: bar_slot,
      grid_x: grid_x,
      grid_y: grid_y,
      grid_w: grid_w,
      grid_h: grid_h,
      n: max(n, 1),
      tick_placement: cfg.xaxis.tick_placement,
      horizontal: horizontal,
      scale: primary,
      scales: scales,
      y_axes: y_axes,
      x_scale: x_scale,
      x_type: if(x_scale, do: x_scale.type, else: :category),
      value_labels: value_labels,
      legend: legend,
      title_h: title_h
    }
  end

  # Room right of the plot for line end labels, measured by
  # `EexCharts.EndLabels.prepare/2`; 0 unless they are on.
  defp end_label_reserve(%{end_labels: %{enabled: true, reserve: w}}), do: w
  defp end_label_reserve(_cfg), do: 0

  # ── Sparkline ──────────────────────────────────────────────────────────────
  #
  # ApexCharts' `Dimensions.plotCoords` for `chart.sparkline`: no axis gutters,
  # no x-label band and no legend space, so the plot fills the SVG minus the
  # grid padding (zero by default, see `Config.sparkline?/1`). Each padding
  # side is raised to what the marks need: half the stroke width at the top
  # and bottom, and on every side the marker pad.
  defp sparkline_grid(cfg, w, h, title_h) do
    pad = cfg.grid.padding
    m = sparkline_marker_pad(cfg)
    stroke = sparkline_stroke_pad(cfg)

    left = max(pad.left, m)
    right = max(pad.right, m)
    top = pad.top |> max(m) |> max(stroke)
    bottom = pad.bottom |> max(m) |> max(stroke)

    grid_y = title_h + top
    {left, grid_y, max(w - left - right, 1), max(h - grid_y - bottom, 1)}
  end

  # ApexCharts pads by `largestSize / 1.5`, where `largestSize` is the marker
  # radius plus the hover growth. With the default hover offset of 3 that
  # still cuts a marker's outline at the edge (radius 4 + stroke 2 against a
  # 4.7px pad), so the pad is at least the drawn marker: radius plus half its
  # stroke.
  defp sparkline_marker_pad(cfg) do
    mk = cfg.markers

    size =
      [mk.size | Enum.map(mk.discrete, &(&1[:size] || 0))]
      |> List.flatten()
      |> Enum.filter(&is_number/1)
      |> Enum.max(fn -> 0 end)

    if size > 0 do
      hover = if is_number(mk.hover.size), do: mk.hover.size, else: size + mk.hover.size_offset

      stroke_w =
        mk.stroke_width |> List.wrap() |> Enum.filter(&is_number/1) |> Enum.max(fn -> 0 end)

      max(hover / 1.5, size + stroke_w / 2)
    else
      0
    end
  end

  defp sparkline_stroke_pad(cfg) do
    if cfg.stroke.show == false do
      0
    else
      cfg.stroke.width
      |> List.wrap()
      |> Enum.filter(&is_number/1)
      |> Enum.max(fn -> 0 end)
      |> Kernel./(2)
    end
  end

  # Chooses the appropriate scale (linear/nice or logarithmic) for one y-axis.
  defp axis_scale(axis, mn, mx, svg_dim) do
    if axis.logarithmic do
      Scale.log_scale(mn, mx, axis.log_base, axis.force_nice_scale)
    else
      Scale.nice_scale(mn, mx,
        min: axis.min,
        max: axis.max,
        tick_amount: axis.tick_amount,
        step_size: axis.step_size,
        svg_height: svg_dim
      )
    end
  end

  defp axes_label_width(_cfg, []), do: 0

  defp axes_label_width(cfg, axes_with_scales) do
    axes_with_scales
    |> Enum.map(fn {{axis, scale}, _i} ->
      if axis.labels.show do
        scale.ticks
        |> Enum.with_index()
        |> Enum.map(fn {t, i} ->
          LabelText.width(
            y_label(cfg, axis, t, i),
            axis.labels.style.font_size,
            metrics(cfg, axis.labels.style)
          )
        end)
        |> Enum.max(fn -> 0 end)
        |> max(axis.labels.min_width)
        |> min(axis.labels.max_width)
      else
        0
      end
    end)
    |> Enum.sum()
  end

  defp axes_title_width([]), do: 0

  defp axes_title_width(axes_with_scales) do
    axes_with_scales
    |> Enum.map(fn {{axis, _s}, _i} ->
      if axis.title.text, do: axis.title.style.font_size + 10, else: 0
    end)
    |> Enum.sum()
  end

  # How far the last value-axis label sticks out past the right plot edge. The
  # first label overhangs on the left too, but the y-axis gutter already
  # absorbs it, which is also what ApexCharts' `additionalPaddingXLabels` ends
  # up doing for a numeric axis with y labels.
  defp x_label_overhang(cfg, %{ticks: ticks, type: type}) do
    if cfg.xaxis.labels.show and ticks != [] and (cfg.xaxis.labels.rotate || 0) == 0 do
      font = cfg.xaxis.labels.style.font_size

      {0,
       LabelText.width(
         label_text(cfg, type, List.last(ticks)),
         font,
         metrics(cfg, cfg.xaxis.labels.style)
       ) / 2}
    else
      {0, 0}
    end
  end

  # Line/area category axes (`tick_placement: :on`) put the first and last
  # labels on the plot edges, so half of each hangs outside the plot. Reserve
  # only what the existing gutter cannot absorb: a label that already fits
  # moves nothing, a long last category ("2024" at 600px) no longer clips.
  # Overhangs within the 2px error of the width estimate are left alone.
  defp category_edge_overhang(cfg, n, horizontal, left_gutter, right_gutter) do
    labels = cfg.xaxis.labels

    if labels.show and n > 1 and not horizontal and (labels.rotate || 0) == 0 and
         cfg.xaxis.tick_placement != :between and cfg.chart.type != :box_plot do
      cats = cfg.xaxis.categories
      first = if cats == [], do: "1", else: hd(cats)
      last = if cats == [], do: Integer.to_string(n), else: Enum.at(cats, n - 1, List.last(cats))

      half =
        &(LabelText.width(to_string(&1), labels.style.font_size, metrics(cfg, labels.style)) / 2)

      {edge_overflow(half.(first), left_gutter), edge_overflow(half.(last), right_gutter)}
    else
      {0, 0}
    end
  end

  defp edge_overflow(half, gutter) when half - gutter > 2, do: half - gutter
  defp edge_overflow(_half, _gutter), do: 0

  defp label_text(cfg, type, %{value: v, label: label}) do
    input = if type == :numeric, do: v, else: label

    case cfg.xaxis.labels.formatter do
      f when is_function(f, 2) -> f.(input, 0)
      f when is_function(f, 1) -> f.(input)
      _ -> label
    end
  end

  # ── X value scale (numeric / datetime) ─────────────────────────────────────

  defp build_x_scale(_cfg, nil, _grid_w), do: nil

  defp build_x_scale(cfg, {x_min, x_max}, grid_w) do
    case cfg.xaxis.type do
      :datetime -> datetime_x_scale(cfg, x_min, x_max, grid_w)
      _ -> numeric_x_scale(cfg, x_min, x_max, grid_w)
    end
  end

  defp numeric_x_scale(cfg, x_min, x_max, grid_w) do
    x_min = if is_number(cfg.xaxis.min), do: cfg.xaxis.min, else: x_min
    x_max = if is_number(cfg.xaxis.max), do: cfg.xaxis.max, else: x_max
    x_min = if is_number(cfg.xaxis.range), do: x_max - cfg.xaxis.range, else: x_min

    ticks =
      if is_number(cfg.xaxis.tick_amount),
        do: round(cfg.xaxis.tick_amount),
        else: max(round(grid_w / 150), 1)

    {result, nmin, nmax} = Scale.linear_scale(x_min, x_max, ticks, cfg.xaxis.step_size)

    labels = Enum.map(result, fn v -> %{value: v, label: SVG.fmt_value(v)} end)
    %{type: :numeric, ticks: labels, nice_min: nmin, nice_max: nmax}
  end

  defp datetime_x_scale(cfg, x_min, x_max, grid_w) do
    x_min = if is_number(cfg.xaxis.min), do: cfg.xaxis.min, else: x_min
    x_max = if is_number(cfg.xaxis.max), do: cfg.xaxis.max, else: x_max

    ticks = TimeScale.ticks(x_min, x_max, grid_w)
    labels = Enum.map(ticks, fn t -> %{value: t.value, label: t.label} end)
    %{type: :datetime, ticks: labels, nice_min: x_min, nice_max: x_max}
  end

  # The horizontal value axis of a timeline: the data range as is (no nice
  # rounding, as ApexCharts' timeline), datetime ticks from `TimeScale`, and
  # their labels kept alongside since a `Scale` holds bare tick values.
  # `xaxis.min` / `xaxis.max` bound it like a datetime x-axis.
  defp time_value_scale(cfg, {mn, mx}, grid_w, [_primary | rest]) do
    mn = time_bound(cfg.xaxis.min) || mn || 0
    mx = time_bound(cfg.xaxis.max) || mx || mn
    mx = if mx > mn, do: mx, else: mn + 86_400_000

    ticks = TimeScale.ticks(mn, mx, grid_w)
    scale = %Scale{ticks: Enum.map(ticks, & &1.value), nice_min: mn, nice_max: mx}
    {[scale | rest], Enum.map(ticks, & &1.label)}
  end

  defp time_bound(nil), do: nil
  defp time_bound(v), do: TimeScale.to_ms(v)

  # The last time tick is centred on its value, which can sit close enough to
  # the right edge for half its label to hang past it.
  defp time_label_overhang(_cfg, %{ticks: []}, _labels, _grid_w), do: {0, 0}

  defp time_label_overhang(cfg, scale, labels, grid_w) do
    if cfg.xaxis.labels.show do
      half =
        LabelText.width(
          List.last(labels),
          cfg.xaxis.labels.style.font_size,
          metrics(cfg, cfg.xaxis.labels.style)
        ) / 2

      room =
        (scale.nice_max - List.last(scale.ticks)) / (scale.nice_max - scale.nice_min) * grid_w

      {0, max(half - room - cfg.grid.padding.right, 0)}
    else
      {0, 0}
    end
  end

  @doc """
  Category division for grouped bar-like charts.

  ApexCharts does not simply cut the plot into `n` equal slots for grouped
  bars: it reserves one bar's width at the left, so the division solves
  `slot * (n + ratio / series) = grid_w`. Measured against its box-plot render
  at two container widths, this reproduces the category pitch and the first
  group's position to a tenth of a pixel; an equal-slot division is ~3% out,
  which is several pixels per category.

  Returns `{origin, slot}`, or `{nil, nil}` for chart types that do not group.
  """
  def grouped_slot(cfg, grid_x, grid_w, n, series_len) do
    if cfg.chart.type == :box_plot and series_len > 0 do
      ratio = (cfg |> column_width_ratio() |> max(0.0) |> min(1.0)) / series_len
      slot = grid_w / (n + ratio)
      {grid_x + slot * ratio, slot}
    else
      {nil, nil}
    end
  end

  defp column_width_ratio(cfg) do
    case cfg.plot_options.bar.column_width do
      v when is_binary(v) ->
        case Integer.parse(v) do
          {pct, _} -> pct / 100
          :error -> 0.7
        end

      v when is_number(v) ->
        v / 100

      _ ->
        0.7
    end
  end

  @doc """
  Pixel position a category's axis label is anchored at.

  For grouped bar-like charts this is half a bar to the left of the group's
  centre — the tick sits on the category division, not on the drawn group,
  which is offset by the bar width ApexCharts reserves.
  """
  def category_label_pos(%__MODULE__{bar_slot: slot, bar_origin: origin} = l, i)
      when is_number(slot) do
    origin - (origin - l.grid_x) / 2 + slot * (i + 0.5)
  end

  def category_label_pos(l, i), do: category_pos(l, i)

  @doc "Pixel position of the center of category slot `i` on the category axis."
  def category_pos(%__MODULE__{bar_slot: slot, bar_origin: origin} = _l, i)
      when is_number(slot) do
    origin + slot * (i + 0.5)
  end

  def category_pos(%__MODULE__{horizontal: true} = l, i) do
    slot = l.grid_h / l.n
    l.grid_y + slot * (i + 0.5)
  end

  def category_pos(%__MODULE__{tick_placement: :between} = l, i) do
    slot = l.grid_w / l.n
    l.grid_x + slot * (i + 0.5)
  end

  def category_pos(%__MODULE__{} = l, i) do
    if l.n == 1 do
      l.grid_x + l.grid_w / 2
    else
      l.grid_x + l.grid_w * i / (l.n - 1)
    end
  end

  @doc "Pixel x for a numeric / datetime x value (charts with an x-value scale)."
  def x_value_pos(%__MODULE__{x_scale: xs} = l, x) when is_map(xs) do
    range = xs.nice_max - xs.nice_min

    if range == 0,
      do: l.grid_x + l.grid_w / 2,
      else: l.grid_x + (x - xs.nice_min) / range * l.grid_w
  end

  @doc "Pixel y for a data value on the primary y-axis (vertical charts)."
  def y_for(%__MODULE__{} = l, v), do: y_for(l, v, l.scale)

  @doc "Pixel y for a data value on the given `scale` (log-aware)."
  def y_for(%__MODULE__{} = l, v, %Scale{log: true, log_base: base} = scale) do
    lb = :math.log(base)
    lmin = safe_log(scale.nice_min, lb)
    lmax = safe_log(scale.nice_max, lb)
    range = lmax - lmin
    # Zero and negatives have no logarithm; pin them to the axis floor.
    lv = if is_number(v) and v <= 0, do: lmin, else: safe_log(v, lb)
    l.grid_y + l.grid_h - frac(lv - lmin, range) * l.grid_h
  end

  def y_for(%__MODULE__{} = l, v, %{nice_min: min, nice_max: max}) do
    range = max - min
    l.grid_y + l.grid_h - frac(v - min, range) * l.grid_h
  end

  # Position within a range. A scale whose ends coincide (a log axis over
  # values <= 0, where every log is 0) puts everything at its start instead
  # of dividing by zero.
  defp frac(_offset, range) when range == 0, do: 0.0
  defp frac(offset, range), do: offset / range

  defp safe_log(v, _lb) when not is_number(v) or v <= 0, do: 0.0
  defp safe_log(v, lb), do: :math.log(v) / lb

  @doc "Pixel x for a data value (horizontal bar charts)."
  def x_for(%__MODULE__{} = l, v) do
    %{nice_min: min, nice_max: max} = l.scale
    range = max - min
    l.grid_x + frac(v - min, range) * l.grid_w
  end

  @doc "Pixel y of the zero baseline, clamped into the grid."
  def zero_y(%__MODULE__{} = l) do
    %{nice_min: min, nice_max: max} = l.scale
    y_for(l, 0 |> max(min) |> min(max))
  end

  @doc "Pixel x of the zero baseline for horizontal bars."
  def zero_x(%__MODULE__{} = l) do
    %{nice_min: min, nice_max: max} = l.scale
    x_for(l, 0 |> max(min) |> min(max))
  end

  @doc """
  Rendered width of `text` at `font_size` (px), from the `:arial` advance-width
  table.
  """
  def text_width(text, font_size), do: text_width(text, font_size, :arial)

  @doc """
  Rendered width of `text` at `font_size` (px) using the given font metrics
  (see `EexCharts.FontMetrics`).

  This is the server-side stand-in for ApexCharts' `getBBox`, and it has to be
  close: the result feeds the axis gutters, the legend item widths and the
  label-wrapping decisions, so an error here moves the whole plot rectangle.
  """
  def text_width(text, font_size, metrics) do
    table = FontMetrics.table(metrics)
    fallback = FontMetrics.fallback(metrics)

    text
    |> to_string()
    |> String.to_charlist()
    |> Enum.reduce(0.0, fn c, acc -> acc + Map.get(table, c, fallback) end)
    |> Kernel.*(font_size)
  end

  @doc "The font metrics a config asks for."
  def metrics(cfg), do: cfg.chart.font_metrics

  @doc """
  Font metrics for one styled element: a `style` map may name its own
  `font_metrics`, because a chart can mix font stacks (ApexCharts lets every
  axis, title and legend set its own `fontFamily`).
  """
  def metrics(cfg, style), do: (is_map(style) and style[:font_metrics]) || cfg.chart.font_metrics

  @doc """
  Estimated rendered height of one line of text at `font_size` (px) — the
  server-side stand-in for `getBBox().height`, which for common sans-serif
  faces lands near 1.15 em.
  """
  def text_height(font_size), do: font_size * 1.15

  @doc "Estimated distance from a text's baseline to the top of its box (px)."
  def text_ascent(font_size), do: font_size * 0.95

  @doc """
  Vertical space one row of x-axis labels occupies, accounting for
  `xaxis.labels.rotate`. Unrotated labels are one line tall; a rotated label's
  bounding box grows with the label's own width.
  """
  def rotated_label_height(cfg, categories, font_size) do
    rotate = cfg.xaxis.labels.rotate || 0

    if rotate == 0 do
      font_size
    else
      rad = abs(rotate) * :math.pi() / 180

      # Measure the formatted labels: a formatter that wraps a long category
      # onto two lines halves the box the rotation projects.
      labels =
        categories
        |> Enum.with_index()
        |> Enum.map(fn {c, i} -> format_x_label(cfg, c, i) end)

      max_w =
        labels
        |> Enum.map(&LabelText.width(&1, font_size, metrics(cfg, cfg.xaxis.labels.style)))
        |> Enum.max(fn -> 0 end)

      line_count =
        labels
        |> Enum.map(&LabelText.line_count/1)
        |> Enum.sum()
        |> div(max(length(categories), 1))
        |> max(1)

      h = max_w * :math.sin(rad) + font_size * line_count * :math.cos(rad)
      min(h, cfg.xaxis.labels.max_height || h)
    end
  end

  defp format_x_label(cfg, c, i) do
    case cfg.xaxis.labels.formatter do
      f when is_function(f, 2) -> f.(c, i)
      f when is_function(f, 1) -> f.(c)
      _ -> c
    end
  end

  @doc "Formats a y-axis tick label according to the primary y-axis config."
  def format_y_label(cfg, v), do: format_y_label(cfg, cfg.yaxis, v, 0)

  @doc """
  Formats a y-axis tick label according to a specific axis map.

  `i` is the tick's index; formatters of arity 2 receive it as their second
  argument, matching ApexCharts' `(value, index)` signature (used to thin out
  labels, e.g. showing only every other tick).
  """
  def format_y_label(cfg, axis, v), do: format_y_label(cfg, axis, v, 0)

  def format_y_label(cfg, axis, v, i), do: LabelText.plain(y_label(cfg, axis, v, i))

  @doc """
  A y-axis tick label as the formatter returned it: a string, or lines and
  styled segments for `EexCharts.LabelText` to draw. `format_y_label/4` is the
  same label as plain text.
  """
  def y_label(_cfg, axis, v, i) do
    cond do
      is_function(axis.formatter, 2) ->
        axis.formatter.(v, i)

      is_function(axis.formatter, 1) ->
        axis.formatter.(v)

      is_integer(axis.decimals_in_float) and is_float(v) ->
        :erlang.float_to_binary(v,
          decimals: EexCharts.Limits.count(axis.decimals_in_float, EexCharts.Limits.decimals(), 0)
        )

      true ->
        SVG.fmt_value(v)
    end
  end

  @doc """
  Parses a cartesian data point into `{x, y, z}` for slot index `j`.

  Accepts a plain number (`y`; `x` defaults to the slot index — `j+1` for
  value x-axes, `j` for category), an `[x, y]` / `[x, y, z]` list, or a map
  with `:x`/`:y`/`:z` keys. Datetime x values are converted to unix ms.
  """
  def point(v, j, x_type) when is_number(v) do
    x = if x_type in [:numeric, :datetime], do: j + 1, else: j
    {x, v, nil}
  end

  def point([x, y], _j, x_type), do: {to_x(x, x_type), y, nil}
  def point([x, y, z | _], _j, x_type), do: {to_x(x, x_type), y, z}

  def point(%{} = m, j, x_type) do
    x = m[:x] || m["x"]

    x =
      if is_nil(x),
        do: if(x_type in [:numeric, :datetime], do: j + 1, else: j),
        else: to_x(x, x_type)

    {x, m[:y] || m["y"], m[:z] || m["z"]}
  end

  def point(_v, j, _x_type), do: {j, nil, nil}

  @doc "Converts an x value to a number (unix ms for datetime axes)."
  def to_x(v, :datetime), do: TimeScale.to_ms(v)
  def to_x(v, _type) when is_number(v), do: v

  # On a category axis the slot, not x, places the point, so an x that is not
  # a date (a category name) is fine there.
  def to_x(v, :category) do
    case TimeScale.parse_ms(v) do
      {:ok, ms} -> ms
      :error -> 0
    end
  end

  def to_x(v, _type), do: TimeScale.to_ms(v)

  @doc """
  The effective x-axis kind for a config: `:category`, `:numeric` or
  `:datetime`.

  Horizontal bars and range bars keep their categories on the (vertical) x
  axis whatever `xaxis.type` says: as in ApexCharts, `xaxis.type: :datetime`
  on a horizontal chart describes the value axis (a timeline), see
  `horizontal?/1`.
  """
  def x_type(cfg) do
    cond do
      horizontal?(cfg) -> :category
      cfg.xaxis.type == :datetime -> :datetime
      cfg.xaxis.type == :numeric -> :numeric
      cfg.chart.type in [:scatter, :bubble] -> :numeric
      true -> :category
    end
  end

  @doc "True for horizontal bar and range bar charts (`plot_options.bar.horizontal`)."
  def horizontal?(cfg) do
    get_in(cfg, [:plot_options, :bar, :horizontal]) == true &&
      cfg.chart.type in [:bar, :range_bar, :waterfall]
  end

  @doc "True when the x-axis is positioned by value rather than category slot."
  def value_x?(cfg), do: x_type(cfg) != :category

  @doc """
  Resolves a series' `data` into `[{j, x, y, z}]` tuples using the config's
  x-axis type. Plain-number data on a value x-axis takes its x from
  `xaxis.categories` when those are provided, else its slot index (`j+1`).
  """
  def series_points(cfg, data) do
    xt = x_type(cfg)
    cats = cfg.xaxis.categories
    cats_t = EexCharts.Indexed.new(cats)

    data
    |> Enum.with_index()
    |> Enum.map(fn {v, j} ->
      {x, y, z} = point(v, j, xt)

      x =
        if is_number(v) and cats != [] and xt in [:numeric, :datetime] do
          to_x(EexCharts.Indexed.at(cats_t, j), xt)
        else
          x
        end

      {j, x, y, z}
    end)
  end

  @doc """
  Index of the y-axis that a series binds to. Matches `series_name` first
  (ApexCharts `seriesName`), then falls back to the series' own position,
  then axis 0.
  """
  def axis_index_for(y_axes, s) do
    named =
      Enum.find_index(y_axes, fn a -> a.series_name && to_string(a.series_name) == s.name end)

    cond do
      is_integer(named) -> named
      s.index < length(y_axes) -> s.index
      true -> 0
    end
  end

  @doc "The scale bound to a given series (for multiple y-axes)."
  def scale_for_series(%__MODULE__{scales: scales} = l, s) do
    Enum.at(scales, axis_index_for(l.y_axes, s), l.scale)
  end

  defp dim(v, _default) when is_number(v), do: v
  defp dim(_, default), do: default
end
