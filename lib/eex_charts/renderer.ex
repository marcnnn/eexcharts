defmodule EexCharts.Renderer do
  @moduledoc """
  Assembles a complete chart: SVG (grid, axes, series, legend, hover zones)
  plus server-rendered tooltip HTML. Everything the user hovers over is
  rendered here — the JS hook only toggles visibility and positions the
  tooltip box.
  """

  import EexCharts.SVG

  alias EexCharts.{Charts, Config, DataLabels, Indexed, LabelText, Layout, Legend, Stacking}

  # Circular / hierarchical types own their full SVG assembly.
  @standalone_types %{
    radial_bar: Charts.RadialBar,
    gauge: Charts.Gauge,
    level_meter: Charts.LevelMeter,
    radar: Charts.Radar,
    heatmap: Charts.Heatmap,
    treemap: Charts.Treemap,
    sunburst: Charts.Sunburst,
    unit: Charts.Unit,
    waffle: Charts.Unit
  }

  @doc """
  Renders a chart to an `EexCharts.SVG` element tree (a `<div>` containing the
  SVG and tooltips, or a bare `<svg>` under `static: true`).

  Serialize it with `EexCharts.SVG.to_iodata/1`; `EexCharts.render/4` and
  `EexCharts.to_svg/4` do that at the boundary.

  Params (map): `:id` (required), `:type`, `:series`, `:categories`,
  `:labels`, `:width`, `:height`, `:options`, `:on_click`, `:push_hover`,
  `:on_legend_click`, `:hidden_series`, `:class`.

  Data that cannot be drawn correctly (see `EexCharts.DataError`), or values
  so large that the layout overflows, renders a notice with the reason in
  place of the chart.
  """
  def render(params) do
    do_render(params)
  rescue
    e in EexCharts.DataError ->
      EexCharts.Notice.render(params, e.message)

    # Values or options near the float limits (1.0e308) overflow somewhere
    # in the layout; there is nothing correct left to draw.
    ArithmeticError ->
      EexCharts.Notice.render(params, "Chart values or options are out of the drawable range")
  end

  defp do_render(%{options: %{trellis: %{}}} = params), do: EexCharts.Trellis.render(params)

  defp do_render(params) do
    type = params[:type] || :line
    id = params[:id] || "eexcharts"
    params = if params[:static], do: staticize_params(params), else: params
    {type, params} = Charts.BarFamily.resolve(type, params)

    params =
      params
      |> Map.update(:series, nil, &EexCharts.Numbers.sanitize/1)
      |> Map.update(:categories, nil, &EexCharts.Numbers.sanitize/1)

    opts =
      (params[:options] || %{})
      |> put_if(params[:width], [:chart, :width])
      |> put_if(params[:height], [:chart, :height])
      |> put_if(params[:categories], [:xaxis, :categories])

    cfg = Config.build(type, opts) |> Charts.BarFamily.finalize(params)
    cfg = if params[:static], do: staticize_cfg(cfg), else: cfg
    cfg = Config.index_colors(cfg)

    cond do
      type in [:pie, :donut, :polar_area] ->
        render_pie(cfg, params, id)

      mod = @standalone_types[type] ->
        mod.render_chart(cfg, params, id)

      true ->
        render_cartesian(cfg, params, id)
    end
  end

  @doc "Set of series indexes hidden via legend toggling."
  def hidden_set(params) do
    MapSet.new(params[:hidden_series] || [])
  end

  # ── Static mode (`EexCharts.to_svg/4`) ───────────────────────────────────
  #
  # Static output goes to a rasterizer, not a browser: there is no hook, no
  # hover, and no CSS. Dropping the interactive params keeps `phx-*` bindings
  # out; disabling the tooltip suppresses everything that exists only for the
  # hook (tooltip HTML, crosshair, hover zones, hover markers).

  defp staticize_params(params) do
    params
    |> Map.drop([:on_click, :push_hover, :on_legend_click])
    |> Map.update(:series, nil, &resolve_cfg_vars/1)
  end

  @doc false
  def staticize_cfg(cfg) do
    cfg
    |> put_in([:tooltip, :enabled], false)
    |> resolve_cfg_vars()
  end

  # Rasterizers render `var(…)` as black (the fallback inside is ignored), so
  # resolve fallbacks to their literals config-wide, and in the series too,
  # where per-point colours (`fill_color`, `stroke_color`) live. Doing it on the config —
  # rather than the emitted SVG — also means `Color.shade/2` sees plain hex
  # and never emits `color-mix()`, which rasterizers can't parse either.

  # Structs travelling through the config are opaque data, not nested option
  # maps: a `Date`/`DateTime` category, a `%Decimal{}` value. They are not
  # enumerable, so rebuilding one with `Map.new/2` raises — and even for a
  # struct that is, replacing it with a plain map would lose its type.
  defp resolve_cfg_vars(%_{} = struct), do: struct

  defp resolve_cfg_vars(%{} = map),
    do: Map.new(map, fn {k, v} -> {k, resolve_cfg_vars(v)} end)

  defp resolve_cfg_vars(list) when is_list(list), do: Enum.map(list, &resolve_cfg_vars/1)
  defp resolve_cfg_vars(value) when is_binary(value), do: EexCharts.Color.resolve_vars(value)
  defp resolve_cfg_vars(value), do: value

  defp put_if(opts, nil, _path), do: opts

  defp put_if(opts, value, path) do
    nested = path |> Enum.reverse() |> Enum.reduce(value, fn key, acc -> %{key => acc} end)
    Config.deep_merge(opts, nested)
  end

  # ── Cartesian (line / area / bar) ────────────────────────────────────────

  defp render_cartesian(cfg, params, id) do
    cfg = Stacking.prepare(cfg)
    {cfg, all_series} = prepare_series(cfg, normalize_series(params[:series]))
    cfg = EexCharts.EndLabels.prepare(cfg, all_series)
    hidden = hidden_set(params)
    series = Enum.reject(all_series, &MapSet.member?(hidden, &1.index))

    names = Legend.names(cfg, Enum.map(all_series, & &1.name))
    n = series |> Enum.map(&length(&1.data)) |> Enum.max(fn -> 0 end)
    n = max(n, length(cfg.xaxis.categories))
    n = if cfg.chart.type == :range_bar, do: Charts.RangeBar.row_count(cfg, series, n), else: n
    series = Stacking.annotate(cfg, series, n)

    base_range =
      if(Stacking.enabled?(cfg), do: Stacking.data_range(series), else: data_range(cfg, series))
      |> EexCharts.Goals.extend_range(series)

    {y_min, y_max} = log_axis_range(cfg, hd(Config.yaxes(cfg)), series, base_range)

    y_axes = Config.yaxes(cfg)

    y_ranges =
      if length(y_axes) > 1 do
        per_axis_y_ranges(cfg, series, y_axes)
      else
        [{y_min, y_max}]
      end

    x_range = if Layout.value_x?(cfg), do: x_value_range(cfg, series, n), else: nil

    l = Layout.build(cfg, names, n, y_ranges, x_range)

    {cfg, l} =
      Charts.RangeBar.fit_labels(cfg, series, l, &Layout.build(&1, names, n, y_ranges, x_range))

    categories =
      if cfg.chart.type == :histogram,
        do: Charts.Histogram.bin_labels(all_series),
        else: categories(cfg, n)

    bar? = cfg.chart.type in [:bar, :waterfall]

    series_io =
      case cfg.chart.type do
        :bar ->
          {io, _bars} = Charts.Bar.render(cfg, series, l, id: id, on_click: params[:on_click])
          io

        :candlestick ->
          Charts.Candlestick.render(cfg, series, l, on_click: params[:on_click])

        :box_plot ->
          Charts.BoxPlot.render(cfg, series, l, on_click: params[:on_click])

        :histogram ->
          Charts.Histogram.render(cfg, series, l, on_click: params[:on_click])

        :violin ->
          Charts.Violin.render(cfg, series, l, on_click: params[:on_click])

        :range_bar ->
          Charts.RangeBar.render(cfg, series, l, id: id, on_click: params[:on_click])

        :waterfall ->
          Charts.Waterfall.render(cfg, series, l, id: id, on_click: params[:on_click])

        t when t in [:scatter, :bubble] ->
          Charts.Scatter.render(cfg, series, l, id, on_click: params[:on_click])

        _ ->
          Charts.Line.render(cfg, series, l, id)
      end

    hover_markers =
      if cfg.chart.type in [:line, :area, :streamgraph] and !params[:static],
        do: Charts.Line.hover_markers(cfg, series, l),
        else: []

    # For bar charts the zones sit *behind* the bars, so bars keep their
    # :hover styling and phx-click; the bars themselves carry data-j for the
    # tooltip. For line/area the zones sit on top of everything. Value x-axes
    # (numeric/datetime/scatter) have no category slots, so the markers
    # themselves are the hover targets — no band zones.
    zones = if Layout.value_x?(cfg), do: [], else: hover_zones(cfg, l, params)

    # Range bar zones are drawn over the bars. With per-point tooltips every bar
    # is its own hover (and click) target, so a row zone on top would swallow
    # the pointer before it reaches the bar: leave the zones out.
    zones =
      if cfg.chart.type == :range_bar and Charts.RangeBar.per_point_tooltips?(cfg),
        do: [],
        else: zones

    svg =
      svg_open(cfg, l, id, [
        background(cfg, l),
        title(cfg, l),
        plot_background(cfg, l, id),
        grid_lines(cfg, l),
        if(bar?, do: zones, else: []),
        el("g", %{class: "eexcharts-inner"}, series_io),
        data_labels(cfg, series, l),
        EexCharts.Annotations.render(cfg, l),
        axes(cfg, l, categories),
        Legend.render(l.legend, cfg, l,
          hidden: if(Legend.custom?(cfg), do: MapSet.new(), else: hidden),
          on_click: if(Legend.custom?(cfg), do: nil, else: params[:on_legend_click])
        ),
        hover_markers,
        crosshair(cfg, l),
        if(bar?, do: [], else: zones),
        if(params[:static], do: [], else: EexCharts.Annotations.hover_targets(cfg, l))
      ])

    anno_tips = if params[:static], do: [], else: EexCharts.Annotations.tooltips(cfg)
    container(cfg, params, id, svg, cartesian_tooltips(cfg, series, categories, n, anno_tips))
  end

  @doc """
  Normalizes user series input into `[%{name: binary, data: list, index: i}]`
  where `index` is the series' original position (colors stay stable when
  series are hidden via the legend). Any other key of a series map (`fill`,
  `color`, ...) is kept as given.
  """
  def normalize_series(nil), do: []

  def normalize_series(series) when is_list(series) do
    if series != [] and Enum.all?(series, &is_number/1) do
      # A bare list of numbers is a single anonymous series.
      [%{name: "series-1", data: series, index: 0}]
    else
      series
      |> Enum.with_index()
      |> Enum.map(fn
        {%{} = s, i} ->
          Map.merge(s, %{
            name: to_string(s[:name] || "series-#{i + 1}"),
            data: s[:data] || [],
            index: i,
            group: s[:group]
          })

        {other, i} ->
          %{name: "series-#{i + 1}", data: List.wrap(other), index: i}
      end)
    end
  end

  # Statistical types turn raw observations into drawable points first.
  defp prepare_series(%{chart: %{type: :histogram}} = cfg, s),
    do: Charts.Histogram.prepare(cfg, s)

  defp prepare_series(%{chart: %{type: :violin}} = cfg, s), do: Charts.Violin.prepare(cfg, s)
  defp prepare_series(%{chart: %{type: :bar}} = cfg, s), do: {cfg, Charts.Bar.prepare(s)}
  defp prepare_series(%{chart: %{type: :range_bar}} = cfg, s), do: Charts.RangeBar.prepare(cfg, s)
  defp prepare_series(cfg, series), do: {cfg, series}

  defp data_range(cfg, series) do
    case cfg.chart.type do
      :candlestick -> Charts.Candlestick.data_range(series)
      :box_plot -> Charts.BoxPlot.data_range(series)
      :histogram -> Charts.Histogram.data_range(series)
      :violin -> Charts.Violin.data_range(series)
      :range_bar -> Charts.RangeBar.data_range(series)
      :waterfall -> Charts.Waterfall.data_range(series)
      :bar -> Charts.StackGroups.data_range(cfg, series) || numeric_data_range(cfg, series)
      t when t in [:scatter, :bubble] -> Charts.Scatter.data_range(series)
      _ -> numeric_data_range(cfg, series)
    end
  end

  # Per-y-axis value ranges for multiple y-axes.
  defp per_axis_y_ranges(cfg, series, y_axes) do
    Enum.map(0..(length(y_axes) - 1), fn ai ->
      ys =
        for s <- series,
            Layout.axis_index_for(y_axes, s) == ai,
            {_j, _x, y, _z} <- Layout.series_points(cfg, s.data),
            is_number(y),
            do: y

      range =
        case ys do
          [] -> {nil, nil}
          _ -> Enum.min_max(ys)
        end

      log_axis_range(
        cfg,
        Enum.at(y_axes, ai),
        Enum.filter(series, &(Layout.axis_index_for(y_axes, &1) == ai)),
        range
      )
    end)
  end

  # A log axis cannot start at 0 (bars pin their baseline there). When the
  # data dips below 1, start the axis at the smallest positive value so its
  # sub-unit decades show (see `Scale.log_scale/4`); otherwise keep the
  # range as it was.
  defp log_axis_range(cfg, %{logarithmic: true}, series, {mn, mx})
       when is_number(mn) and mn <= 0 do
    positive_min =
      for(
        s <- series,
        {_j, _x, y, _z} <- Layout.series_points(cfg, s.data),
        is_number(y) and y > 0,
        do: y
      )
      |> Enum.min(fn -> nil end)

    if is_number(positive_min) and positive_min < 1, do: {positive_min, mx}, else: {mn, mx}
  end

  defp log_axis_range(_cfg, _axis, _series, range), do: range

  # Overall x-value range for numeric / datetime / scatter x-axes.
  defp x_value_range(cfg, series, n) do
    xs =
      for s <- series,
          {_j, x, _y, _z} <- Layout.series_points(cfg, s.data),
          is_number(x),
          do: x

    case xs do
      [] -> {0, max(n, 1)}
      _ -> Enum.min_max(xs)
    end
  end

  defp numeric_data_range(cfg, series) do
    values =
      if cfg.chart.stacked and cfg.chart.type == :bar do
        # Stacked: extremes are the per-category positive and negative sums.
        n = series |> Enum.map(&length(&1.data)) |> Enum.max(fn -> 0 end)
        columns = Enum.map(series, &Indexed.new(&1.data))

        Enum.flat_map(0..max(n - 1, 0), fn j ->
          vals = columns |> Enum.map(&Indexed.at(&1, j)) |> Enum.filter(&is_number/1)
          pos = vals |> Enum.filter(&(&1 >= 0)) |> Enum.sum()
          neg = vals |> Enum.filter(&(&1 < 0)) |> Enum.sum()
          [pos, neg]
        end)
      else
        series |> Enum.flat_map(& &1.data) |> Enum.filter(&is_number/1)
      end

    case values do
      [] ->
        {nil, nil}

      _ ->
        {min_v, max_v} = Enum.min_max(values)

        # ApexCharts: bar baselines sit at zero.
        if cfg.chart.type == :bar do
          cond do
            min_v >= 0 -> {0, max_v}
            max_v <= 0 -> {min_v, 0}
            true -> {min_v, max_v}
          end
        else
          {min_v, max_v}
        end
    end
  end

  @doc false
  def categories(cfg, n) do
    case cfg.xaxis.categories do
      [] -> Enum.map(1..max(n, 1), &to_string/1)
      cats -> Enum.map(cats, &to_string/1)
    end
  end

  @doc false
  def svg_open(cfg, l, id, children) do
    el(
      "svg",
      %{
        id: "#{id}-svg",
        viewBox: "0 0 #{fmt(l.w)} #{fmt(l.h)}",
        xmlns: "http://www.w3.org/2000/svg",
        class: "eexcharts-svg",
        font_family: cfg.chart.font_family,
        shape_rendering: sparkline_shape_rendering(cfg),
        style: svg_style(cfg, l)
      },
      children
    )
  end

  # A sparkline's bars are a few pixels wide and their edges land on half
  # pixels (a 160px row of 16 bars puts the first at x = 1.5), so a static
  # render blurs every edge. Snap them; lines and arcs keep anti-aliasing.
  @crisp_types [:bar, :range_bar, :waterfall, :histogram]

  defp sparkline_shape_rendering(%{chart: %{type: type}} = cfg) when type in @crisp_types do
    if Config.sparkline?(cfg), do: "crispEdges"
  end

  defp sparkline_shape_rendering(_cfg), do: nil

  defp svg_style(cfg, l) do
    if cfg.chart.pixel_perfect,
      do: style(width: "#{fmt(l.w)}px", height: "#{fmt(l.h)}px", display: "block"),
      else: style(width: "100%", height: "auto", display: "block")
  end

  @doc false
  def background(cfg, l) do
    if cfg.chart.background not in [nil, ""] do
      el("rect", %{x: 0, y: 0, width: l.w, height: l.h, fill: cfg.chart.background})
    else
      []
    end
  end

  @doc false
  def title(cfg, l) do
    if cfg.title.text do
      style = cfg.title.style

      {x, anchor} =
        case cfg.title.align do
          :center -> {l.w / 2, "middle"}
          :right -> {l.w - 10, "end"}
          _ -> {10, "start"}
        end

      el(
        "text",
        %{
          x: x + cfg.title.offset_x,
          y: cfg.title.margin + style.font_size + cfg.title.offset_y,
          text_anchor: anchor,
          fill: style.color || cfg.chart.fore_color,
          font_size: style.font_size,
          font_weight: style.font_weight,
          class: "eexcharts-title"
        },
        esc(cfg.title.text)
      )
    else
      []
    end
  end

  # ── Plot-area background ─────────────────────────────────────────────────
  #
  # A solid fill or a CSS-`linear-gradient`-equivalent ramp painted across the
  # grid rectangle, behind the grid lines and series. The gradient geometry
  # follows the CSS spec: `angle` is measured clockwise from "to top", and the
  # gradient line runs through the box center with length
  # `|w·sin a| + |h·cos a|`, so the ramp matches a CSS `linear-gradient`
  # rendered over the same rectangle.
  @doc false
  def plot_background(cfg, l, id) do
    bg = cfg.grid.background

    cond do
      is_map(bg) and is_map(bg.gradient) -> gradient_background(bg, l, id)
      is_binary(bg[:fill]) -> [plot_rect(l, bg.fill, bg.opacity)]
      true -> []
    end
  end

  defp gradient_background(bg, l, id) do
    g = bg.gradient
    angle = (g[:angle] || 180) * :math.pi() / 180
    {sa, ca} = {:math.sin(angle), :math.cos(angle)}
    len = abs(l.grid_w * sa) + abs(l.grid_h * ca)
    {cx, cy} = {l.grid_x + l.grid_w / 2, l.grid_y + l.grid_h / 2}
    # CSS y grows downward, so the "to top" direction is -y.
    {dx, dy} = {sa * len / 2, -ca * len / 2}

    grad_id = "#{id}-plot-gradient"

    stops =
      Enum.map(g[:stops] || [], fn {offset, color} ->
        el("stop", %{offset: "#{fmt(offset)}%", "stop-color": color})
      end)

    [
      el("defs", %{}, [
        el(
          "linearGradient",
          %{
            id: grad_id,
            gradientUnits: "userSpaceOnUse",
            x1: cx - dx,
            y1: cy - dy,
            x2: cx + dx,
            y2: cy + dy
          },
          stops
        )
      ]),
      plot_rect(l, "url(##{grad_id})", bg.opacity)
    ]
  end

  defp plot_rect(l, fill, opacity) do
    el("rect", %{
      class: "eexcharts-plot-background",
      x: l.grid_x,
      y: l.grid_y,
      width: l.grid_w,
      height: l.grid_h,
      fill: fill,
      fill_opacity: opacity
    })
  end

  defp grid_lines(cfg, l) do
    if cfg.grid.show do
      dash = if cfg.grid.stroke_dash_array > 0, do: cfg.grid.stroke_dash_array

      value_lines =
        if cfg.grid.yaxis_lines do
          Enum.map(l.scale.ticks, fn t ->
            if l.horizontal do
              x = Layout.x_for(l, t)
              grid_line(cfg, x, l.grid_y, x, l.grid_y + l.grid_h, dash)
            else
              y = Layout.y_for(l, t)
              grid_line(cfg, l.grid_x, y, l.grid_x + l.grid_w, y, dash)
            end
          end)
        else
          []
        end

      category_lines =
        cond do
          not cfg.grid.xaxis_lines ->
            []

          l.horizontal ->
            Enum.map(0..(l.n - 1), fn i ->
              p = Layout.category_pos(l, i)
              grid_line(cfg, l.grid_x, p, l.grid_x + l.grid_w, p, dash)
            end)

          true ->
            Enum.map(x_tick_positions(l), fn p ->
              grid_line(cfg, p, l.grid_y, p, l.grid_y + l.grid_h, dash)
            end)
        end

      el("g", %{class: "eexcharts-grid"}, [value_lines, category_lines])
    else
      []
    end
  end

  defp grid_line(cfg, x1, y1, x2, y2, dash) do
    el("line", %{
      class: "eexcharts-grid-line",
      x1: x1,
      y1: y1,
      x2: x2,
      y2: y2,
      stroke: cfg.grid.border_color,
      stroke_width: cfg.grid.border_width,
      stroke_dasharray: dash
    })
  end

  # ── Axes ─────────────────────────────────────────────────────────────────

  defp axes(cfg, l, categories) do
    [
      axis_border(cfg, l),
      value_axis_labels(cfg, l),
      category_axis_labels(cfg, l, categories),
      y_axis_title(cfg, l),
      x_axis_title(cfg, l)
    ]
  end

  # X-axis title, centered under the plot below the category labels.
  defp x_axis_title(cfg, l) do
    t = cfg.xaxis.title

    if t.text do
      style = t.style
      tick_h = if cfg.xaxis.axis_ticks.show, do: cfg.xaxis.axis_ticks.height, else: 0
      label_h = if cfg.xaxis.labels.show, do: cfg.xaxis.labels.style.font_size + 4, else: 0

      el(
        "text",
        %{
          class: "eexcharts-xaxis-title",
          x: l.grid_x + l.grid_w / 2 + t.offset_x,
          y: l.grid_y + l.grid_h + tick_h + label_h + style.font_size + 10 + t.offset_y,
          text_anchor: "middle",
          fill: style.color || cfg.chart.fore_color,
          font_family: style.font_family,
          font_size: style.font_size,
          font_weight: style.font_weight
        },
        esc(t.text)
      )
    else
      []
    end
  end

  defp axis_border(cfg, l) do
    border =
      if cfg.xaxis.axis_border.show do
        el("line", %{
          class: "eexcharts-axis-border",
          x1: l.grid_x,
          y1: l.grid_y + l.grid_h,
          x2: l.grid_x + l.grid_w,
          y2: l.grid_y + l.grid_h,
          stroke: cfg.xaxis.axis_border.color,
          stroke_width: cfg.xaxis.axis_border.height
        })
      else
        []
      end

    ticks =
      if cfg.xaxis.axis_ticks.show and not l.horizontal do
        Enum.map(x_tick_positions(l), fn x ->
          el("line", %{
            class: "eexcharts-axis-tick",
            x1: x,
            y1: l.grid_y + l.grid_h,
            x2: x,
            y2: l.grid_y + l.grid_h + cfg.xaxis.axis_ticks.height,
            stroke: cfg.xaxis.axis_ticks.color
          })
        end)
      else
        []
      end

    [border, ticks]
  end

  # X positions for tick marks / vertical grid lines: scale ticks for a value
  # x-axis, category slots otherwise.
  defp x_tick_positions(%Layout{x_scale: xs} = l) when is_map(xs) do
    Enum.map(xs.ticks, fn %{value: v} -> Layout.x_value_pos(l, v) end)
  end

  defp x_tick_positions(l), do: Enum.map(0..(l.n - 1), fn i -> Layout.category_pos(l, i) end)

  # Value labels: left/right for vertical charts (one group per y-axis;
  # `opposite: true` axes render on the right), bottom for horizontal bars.
  defp value_axis_labels(cfg, l) do
    if l.horizontal do
      horizontal_value_labels(cfg, l)
    else
      labels =
        l.y_axes
        |> Enum.zip(l.scales)
        |> Enum.map(fn {axis, scale} -> vertical_axis_labels(cfg, l, axis, scale) end)

      el("g", %{class: "eexcharts-yaxis-labels"}, labels)
    end
  end

  defp vertical_axis_labels(cfg, l, axis, scale) do
    if axis.show and axis.labels.show do
      style = axis.labels.style
      color = axis_label_color(style.colors, cfg.chart.fore_color)

      # Gap and vertical nudge measured against ApexCharts' own axis labels.
      {x, anchor} =
        if axis.opposite,
          do: {l.grid_x + l.grid_w + 6, "start"},
          else: {l.grid_x - 6, "end"}

      scale.ticks
      |> Enum.with_index()
      |> Enum.map(fn {t, i} ->
        el(
          "text",
          %{
            class: "eexcharts-yaxis-label",
            x: x + axis.labels.offset_x,
            y: Layout.y_for(l, t, scale) + 1 + axis.labels.offset_y,
            text_anchor: anchor,
            dominant_baseline: "central",
            fill: color,
            font_family: style.font_family,
            font_size: style.font_size,
            font_weight: style.font_weight
          },
          LabelText.content(
            Layout.y_label(cfg, axis, t, i),
            x + axis.labels.offset_x,
            :center,
            "central"
          )
        )
      end)
    else
      []
    end
  end

  # Horizontal bars swap the axes the way `Layout` sizes them: the bottom band
  # (value labels) belongs to `xaxis.labels`, the left gutter (category
  # labels) to `yaxis.labels`.
  defp horizontal_value_labels(cfg, l) do
    axis = hd(l.y_axes)

    if axis.show and cfg.xaxis.labels.show do
      style = axis.labels.style
      color = axis_label_color(style.colors, cfg.chart.fore_color)

      labels =
        l.scale.ticks
        |> Enum.with_index()
        |> Enum.map(fn {t, i} ->
          el(
            "text",
            %{
              x: Layout.x_for(l, t),
              y: l.grid_y + l.grid_h + style.font_size + 8,
              text_anchor: "middle",
              fill: color,
              font_size: style.font_size,
              font_weight: style.font_weight
            },
            esc(horizontal_value_label(cfg, l, axis, t, i))
          )
        end)

      el("g", %{class: "eexcharts-yaxis-labels"}, labels)
    else
      []
    end
  end

  # A timeline's value axis is a time scale: its labels come with the layout
  # and, as on a datetime x-axis, the x-axis formatter gets them formatted.
  defp horizontal_value_label(cfg, %Layout{value_labels: [_ | _] = labels}, _axis, _t, i),
    do: LabelText.plain(format_x_label(cfg, Enum.at(labels, i), i))

  defp horizontal_value_label(cfg, _l, axis, t, _i), do: Layout.format_y_label(cfg, axis, t)

  @doc false
  # Value x-axis labels for charts that own their SVG assembly (heatmap).
  def value_x_axis_labels(cfg, %Layout{} = l), do: category_axis_labels(cfg, l, [])

  # Value x-axis (numeric / datetime): labels sit at scale-tick positions,
  # placed by x value rather than category slot.
  defp category_axis_labels(cfg, %Layout{x_scale: xs} = l, _categories) when is_map(xs) do
    if cfg.xaxis.labels.show do
      style = cfg.xaxis.labels.style
      color = axis_label_color(style.colors, cfg.chart.fore_color)
      tick_h = if cfg.xaxis.axis_ticks.show, do: cfg.xaxis.axis_ticks.height, else: 0

      labels =
        xs.ticks
        |> Enum.with_index()
        |> Enum.map(fn {%{value: v, label: label}, i} ->
          # ApexCharts hands a numeric axis' formatter the raw value; a
          # datetime axis gets the already-formatted string.
          formatter_input = if xs.type == :numeric, do: v, else: label

          x_label_text(
            cfg,
            Layout.x_value_pos(l, v),
            l.grid_y + l.grid_h + tick_h + style.font_size + 6,
            format_x_label(cfg, formatter_input, i),
            style,
            color
          )
        end)

      el("g", %{class: "eexcharts-xaxis-labels"}, labels)
    else
      []
    end
  end

  # Category labels: bottom for vertical charts, left for horizontal bars.
  defp category_axis_labels(cfg, l, categories) do
    if if(l.horizontal, do: hd(l.y_axes).labels.show, else: cfg.xaxis.labels.show) do
      style = cfg.xaxis.labels.style
      color = axis_label_color(style.colors, cfg.chart.fore_color)
      tick_h = if cfg.xaxis.axis_ticks.show, do: cfg.xaxis.axis_ticks.height, else: 0

      max_label_w =
        categories
        |> Enum.map(&Layout.text_width(&1, style.font_size, Layout.metrics(cfg, style)))
        |> Enum.max(fn -> 0 end)

      # Thin labels that would overlap (ApexCharts hideOverlappingLabels).
      # Rotated labels stack diagonally, so their horizontal footprint is only
      # the projection of the box — and `hide_overlapping_labels: false` keeps
      # every label regardless.
      step =
        cond do
          l.n <= 1 -> 1
          l.horizontal -> horizontal_category_step(cfg, l, categories, style)
          not cfg.xaxis.labels.hide_overlapping_labels -> 1
          (cfg.xaxis.labels.rotate || 0) != 0 -> 1
          true -> max(1, ceil(l.n * (max_label_w + 10) / l.grid_w))
        end

      labels =
        categories
        |> Enum.with_index()
        |> Enum.filter(fn {_c, i} -> rem(i, step) == 0 end)
        |> Enum.map(fn {c, i} ->
          text = format_x_label(cfg, c, i)

          if l.horizontal do
            el(
              "text",
              %{
                class: "eexcharts-xaxis-label",
                x: l.grid_x - 8,
                y: Layout.category_pos(l, i),
                text_anchor: "end",
                dominant_baseline: "central",
                fill: color,
                font_size: style.font_size,
                font_weight: style.font_weight
              },
              LabelText.content(text, l.grid_x - 8, :down, "central")
            )
          else
            x_label_text(
              cfg,
              Layout.category_label_pos(l, i),
              l.grid_y + l.grid_h + tick_h + style.font_size + 6,
              text,
              style,
              color
            )
          end
        end)

      el("g", %{class: "eexcharts-xaxis-labels"}, labels)
    else
      []
    end
  end

  # Horizontal bars stack their category labels down the left gutter. When
  # the slots are shorter than a label is tall, keep every k-th label (k the
  # smallest step that leaves each kept label a full line plus a 2px gap) so
  # the survivors stay evenly spaced instead of piling into each other.
  defp horizontal_category_step(cfg, l, categories, style) do
    if cfg.xaxis.labels.hide_overlapping_labels do
      lines =
        categories
        |> Enum.with_index()
        |> Enum.map(fn {c, i} -> LabelText.line_count(format_x_label(cfg, c, i)) end)
        |> Enum.max(fn -> 1 end)

      need = lines * Layout.text_height(style.font_size) + 2
      max(1, ceil(need / (l.grid_h / l.n) - 1.0e-9))
    else
      1
    end
  end

  # One bottom x-axis label, honoring `xaxis.labels.rotate` (negative angles
  # tilt the text counter-clockwise, anchoring its right edge at the tick like
  # ApexCharts does).
  defp x_label_text(cfg, x, y, text, style, color) do
    labels = cfg.xaxis.labels
    deg = labels.rotate || 0
    x = x + labels.offset_x
    y = y + labels.offset_y

    {anchor, transform} =
      if deg == 0 do
        {"middle", nil}
      else
        anchor = if deg < 0, do: "end", else: "start"
        {anchor, rotate(deg, x, y)}
      end

    el(
      "text",
      %{
        class: "eexcharts-xaxis-label",
        x: x,
        y: y,
        transform: transform,
        text_anchor: anchor,
        fill: color,
        font_family: style.font_family,
        font_size: style.font_size,
        font_weight: style.font_weight
      },
      LabelText.content(text, x)
    )
  end

  # A formatter of arity 2 also receives the label's index (ApexCharts passes
  # the tick's position). It may return anything `EexCharts.LabelText` draws:
  # several lines, each anchored at the same x (so they also work under a
  # rotation transform), and styled segments within a line.
  defp format_x_label(cfg, c, i) do
    case cfg.xaxis.labels.formatter do
      f when is_function(f, 2) -> f.(c, i)
      f when is_function(f, 1) -> f.(c)
      _ -> to_string(c)
    end
  end

  defp axis_label_color(nil, fore), do: fore
  defp axis_label_color([], fore), do: fore
  defp axis_label_color([c | _], _fore), do: c
  defp axis_label_color(c, _fore) when is_binary(c), do: c

  defp y_axis_title(cfg, l) do
    Enum.map(l.y_axes, fn axis -> one_y_axis_title(cfg, l, axis) end)
  end

  defp one_y_axis_title(cfg, l, axis) do
    if axis.title.text do
      style = axis.title.style
      # ApexCharts hugs the left edge a little tighter and centres the rotated
      # title slightly below the plot's midline.
      # The offsets move the anchor before it is rotated about, so they shift
      # the title on screen (offset_x right, offset_y down) rather than along
      # its own, rotated text direction.
      x = if axis.opposite, do: l.w - style.font_size + 6, else: style.font_size - 6
      x = x + axis.title.offset_x
      y = l.grid_y + l.grid_h / 2 + 4 + axis.title.offset_y
      deg = if axis.opposite, do: 90, else: -90

      el(
        "text",
        %{
          class: "eexcharts-yaxis-title",
          x: x,
          y: y,
          transform: rotate(deg, x, y),
          text_anchor: "middle",
          fill: style.color || cfg.chart.fore_color,
          font_family: style.font_family,
          font_size: style.font_size,
          font_weight: style.font_weight
        },
        esc(axis.title.text)
      )
    else
      []
    end
  end

  # ── Data labels ──────────────────────────────────────────────────────────

  defp data_labels(cfg, series, l) do
    if cfg.data_labels.enabled do
      case cfg.chart.type do
        :bar -> bar_data_labels(cfg, series, l)
        :waterfall -> Charts.Waterfall.data_labels(cfg, series, l)
        :range_bar -> range_bar_data_labels(cfg, series, l)
        _ -> point_data_labels(cfg, series, l)
      end
    else
      []
    end
  end

  defp range_bar_data_labels(%{plot_options: %{bar: %{is_dumbbell: true}}} = cfg, series, l),
    do: point_data_labels(cfg, series, l)

  defp range_bar_data_labels(cfg, series, l), do: Charts.RangeBar.data_labels(cfg, series, l)

  defp bar_data_labels(cfg, series, l) do
    dl = cfg.data_labels
    position = cfg.plot_options.bar.data_labels.position

    labels =
      cfg
      |> Charts.Bar.positions(series, l)
      |> Enum.reject(&(&1.h == 0 and &1.w == 0))
      |> Enum.map(fn r ->
        {x, y} =
          cond do
            l.horizontal and position == :center -> {r.x + r.w / 2, r.y + r.h / 2}
            l.horizontal -> {r.x + r.w - 10, r.y + r.h / 2}
            true -> bar_label_pos(position, r, dl)
          end

        x = x + DataLabels.offset(dl.offset_x, r.value, r.series, r.index)
        y = y + DataLabels.offset(dl.offset_y, r.value, r.series, r.index)
        text = format_data_label(cfg, r.value)
        box = DataLabels.box(x, y, text, dl.style.font_size, Layout.metrics(cfg, dl.style))

        node =
          el(
            "text",
            %{
              x: x,
              y: y,
              text_anchor: "middle",
              dominant_baseline: "central",
              fill:
                EexCharts.PointStyle.label_color(
                  cfg,
                  r.style,
                  data_label_color(dl, r.series, r.color)
                ),
              font_size: dl.style.font_size,
              font_weight: dl.style.font_weight,
              class: "eexcharts-datalabel"
            },
            esc(text)
          )

        {r.series, box, node}
      end)

    el("g", %{class: "eexcharts-datalabels"}, visible_labels(dl, labels))
  end

  # `{series, box, node}` triples -> the nodes left after optional balanced
  # overlap hiding (`data_labels.hide_overlapping`).
  defp visible_labels(dl, labels) do
    labels = if dl.hide_overlapping, do: DataLabels.hide_overlapping(labels), else: labels
    Enum.map(labels, fn {_s, _box, node} -> node end)
  end

  # For a vertical bar the position names an edge of the rect, not the end the
  # value sits at. The top edge of a bar hanging below zero is the zero line,
  # so :top and :bottom stay distinct on either side of zero.
  defp bar_label_pos(:center, r, _dl), do: {r.x + r.w / 2, r.y + r.h / 2}
  defp bar_label_pos(:bottom, r, _dl), do: {r.x + r.w / 2, r.y + r.h - 4}
  defp bar_label_pos(_top, r, dl), do: {r.x + r.w / 2, r.y + dl.style.font_size}

  defp point_data_labels(cfg, series, l) do
    dl = cfg.data_labels

    labels =
      Enum.flat_map(series, fn s ->
        i = s.index
        color = Config.color_at(cfg, i)
        hi = Stacking.indexed_hi(s)

        s.data
        |> Enum.with_index()
        |> point_label_positions(cfg, l, dl, i)
        |> Enum.map(fn
          {v, j, x, _y} when hi != nil -> {v, j, x, Stacking.label_y(hi, l, j, v, dl)}
          point -> point
        end)
        |> Enum.map(fn {v, j, x, y} ->
          text = format_data_label(cfg, v, i, j)

          fs = dl.style.font_size

          # ApexCharts measures the rendered text and pads the box by
          # `padding` horizontally and `padding / 2` vertically (halved again
          # at the top) — `addBackgroundToDataLabel`.
          pill =
            if dl.background.enabled do
              tw = Layout.text_width(text, fs, Layout.metrics(cfg, dl.style))
              pad_h = dl.background.padding
              pad_v = dl.background.padding_y || dl.background.padding / 2

              el("rect", %{
                class: "eexcharts-datalabel-bg",
                x: x - tw / 2 - pad_h,
                y: y - Layout.text_height(fs) / 2 - pad_v / 2 + dl.background.offset_y,
                width: tw + pad_h * 2,
                height: Layout.text_height(fs) + pad_v,
                rx: dl.background.border_radius,
                fill: color,
                fill_opacity: dl.background.opacity,
                stroke: dl.background.border_color,
                stroke_width: dl.background.border_width
              })
            else
              []
            end

          text_color =
            if dl.background.enabled,
              do: EexCharts.Color.legible(dl.background.fore_color, color),
              else: data_label_color(dl, i, color)

          box =
            if dl.background.enabled do
              pad_v = dl.background.padding_y || dl.background.padding / 2

              DataLabels.box(
                x,
                y + dl.background.offset_y,
                text,
                fs,
                Layout.metrics(cfg, dl.style),
                dl.background.padding,
                pad_v / 2
              )
            else
              DataLabels.box(x, y, text, fs, Layout.metrics(cfg, dl.style))
            end

          {i, box,
           [
             pill,
             el(
               "text",
               %{
                 x: x,
                 y: y,
                 text_anchor: "middle",
                 dominant_baseline: "central",
                 fill: text_color,
                 font_family: dl.style.font_family,
                 font_size: fs,
                 font_weight: dl.style.font_weight,
                 class: "eexcharts-datalabel"
               },
               esc(text)
             )
           ]}
        end)
      end)

    el("g", %{class: "eexcharts-datalabels"}, visible_labels(dl, labels))
  end

  # Positions for one series' point labels. Category charts place labels above
  # the category slot; value x-axes (scatter/bubble) place them at the point,
  # nudged by `stroke_width` the way ApexCharts' `drawDataLabel` does.
  defp point_label_positions(indexed_data, cfg, l, dl, i) do
    off_x = fn v, j -> DataLabels.offset(dl.offset_x, v, i, j) end
    off_y = fn v, j -> DataLabels.offset(dl.offset_y, v, i, j) end

    if Layout.value_x?(cfg) do
      indexed_data
      |> Enum.map(fn {v, j} ->
        {x, y, _z} = Layout.point(v, j, Layout.x_type(cfg))

        if is_number(x) and is_number(y) do
          {v, j, Layout.x_value_pos(l, x) + off_x.(v, j),
           Layout.y_for(l, y) + off_y.(v, j) + dl.stroke_width}
        end
      end)
      |> Enum.reject(&is_nil/1)
    else
      indexed_data
      |> Enum.filter(fn {v, _j} -> is_number(v) end)
      |> Enum.map(fn {v, j} ->
        {v, j, Layout.category_pos(l, j) + off_x.(v, j), Layout.y_for(l, v) - 10 + off_y.(v, j)}
      end)
    end
  end

  defp data_label_color(dl, i, fallback) do
    case dl.style.colors do
      nil -> fallback
      [] -> fallback
      colors -> Enum.at(colors, rem(i, length(colors))) || fallback
    end
  end

  defp format_data_label(cfg, v), do: format_data_label(cfg, v, 0, 0)

  # ApexCharts' `dataLabels.formatter(value, {seriesIndex, dataPointIndex})`:
  # arity-2 formatters get the point's coordinates so they can label a scatter
  # point with something other than its value (an org name, say).
  defp format_data_label(cfg, v, i, j) do
    case cfg.data_labels.formatter do
      f when is_function(f, 2) -> to_string(f.(v, %{series_index: i, data_point_index: j}))
      f when is_function(f, 1) -> to_string(f.(v))
      _ -> fmt_value(point_label_value(v))
    end
  end

  defp point_label_value([_x, y | _]), do: y
  defp point_label_value(%{y: y}), do: y
  defp point_label_value(%{"y" => y}), do: y
  defp point_label_value(v), do: v

  # ── Hover zones, crosshair, tooltips ─────────────────────────────────────

  defp hover_zones(cfg, l, params) do
    if cfg.tooltip.enabled or params[:on_click] do
      zones =
        Enum.map(0..(l.n - 1), fn j ->
          pos = Layout.category_pos(l, j)

          attrs =
            if l.horizontal do
              slot = l.grid_h / l.n

              %{
                x: l.grid_x,
                y: l.grid_y + slot * j,
                width: l.grid_w,
                height: slot,
                data_cy: pos
              }
            else
              slot =
                if l.tick_placement == :between or l.n == 1,
                  do: l.grid_w / l.n,
                  else: l.grid_w / max(l.n - 1, 1)

              x = max(pos - slot / 2, l.grid_x)
              x_end = min(pos + slot / 2, l.grid_x + l.grid_w)

              %{
                x: x,
                y: l.grid_y,
                width: x_end - x,
                height: l.grid_h,
                data_cx: pos
              }
            end

          attrs =
            Map.merge(attrs, %{
              class: "eexcharts-zone",
              data_j: j,
              fill: "transparent"
            })

          attrs = maybe_click(attrs, params, j)
          el("rect", attrs)
        end)

      el("g", %{class: "eexcharts-zones"}, zones)
    else
      []
    end
  end

  defp maybe_click(attrs, params, j) do
    if params[:on_click] do
      Map.merge(attrs, %{
        "phx-click" => params[:on_click],
        "phx-value-index" => j,
        cursor: "pointer"
      })
    else
      attrs
    end
  end

  defp crosshair(cfg, l) do
    if cfg.tooltip.enabled do
      if l.horizontal do
        el("line", %{
          class: "eexcharts-crosshair",
          x1: l.grid_x,
          x2: l.grid_x + l.grid_w,
          y1: 0,
          y2: 0,
          stroke: "#b6b6b6",
          stroke_dasharray: 3
        })
      else
        el("line", %{
          class: "eexcharts-crosshair",
          x1: 0,
          x2: 0,
          y1: l.grid_y,
          y2: l.grid_y + l.grid_h,
          stroke: "#b6b6b6",
          stroke_dasharray: 3
        })
      end
    else
      []
    end
  end

  # `anno_tips`: point-annotation tooltips; they show even when the series
  # tooltip is off.
  defp cartesian_tooltips(cfg, series, categories, n, anno_tips) do
    if cfg.tooltip.enabled and n > 0 and cfg.chart.type == :range_bar and
         Charts.RangeBar.per_point_tooltips?(cfg) do
      cats = Indexed.new(categories)
      title_for = fn j -> format_tooltip_x(cfg, Indexed.at(cats, j, to_string(j + 1))) end

      tooltip_container(cfg, Charts.RangeBar.point_tooltips(cfg, series, title_for) ++ anno_tips)
    else
      row_tooltips(cfg, series, categories, n, anno_tips)
    end
  end

  defp row_tooltips(cfg, series, categories, n, anno_tips) do
    if cfg.tooltip.enabled and n > 0 do
      cats = Indexed.new(categories)

      range_rows? = cfg.chart.type == :range_bar and not cfg.plot_options.bar.is_dumbbell

      columns =
        Enum.map(series, fn s ->
          range_rows = if range_rows?, do: Charts.RangeBar.tooltip_rows(cfg, s)

          {s, Indexed.new(s.data), EexCharts.Goals.indexed(s), Stacking.indexed_pct(s),
           range_rows}
        end)

      tips =
        Enum.map(0..(n - 1), fn j ->
          title = Indexed.at(cats, j, to_string(j + 1))
          title = format_tooltip_x(cfg, title)

          rows =
            Enum.map(columns, fn {s, data, goals, pct, range_rows} ->
              v = Indexed.at(data, j)

              cond do
                range_rows? ->
                  Map.get(range_rows, j, [])

                v == nil ->
                  []

                cfg.chart.type == :waterfall ->
                  Charts.Waterfall.tooltip_rows(cfg, s, v)

                true ->
                  [
                    tooltip_row(
                      Config.color_at(cfg, s.index),
                      s.name,
                      Stacking.tooltip_value(pct, j, tooltip_value(cfg, v))
                    ),
                    goal_rows(cfg, EexCharts.Goals.of(goals, j))
                  ]
              end
            end)

          el("div", %{class: "eexcharts-tip", data_j: j, hidden: true}, [
            el("div", %{class: "eexcharts-tip-title"}, esc(title)),
            rows
          ])
        end)

      tooltip_container(cfg, tips ++ anno_tips)
    else
      if anno_tips == [], do: [], else: tooltip_container(cfg, anno_tips)
    end
  end

  # v4.7.0 lists a point's goals under its value.
  @doc false
  def goal_rows(cfg, goals) do
    for g <- goals do
      tooltip_row(
        EexCharts.Goals.color(cfg, g),
        to_string(g[:name] || ""),
        format_tooltip_y(cfg, g.value)
      )
    end
  end

  @doc false
  def tooltip_row(color, label, value) do
    el("div", %{class: "eexcharts-tip-row"}, [
      el("span", %{class: "eexcharts-tip-marker", style: style(background: color)}, ""),
      el("span", %{class: "eexcharts-tip-label"}, [esc(label), ": "]),
      el("span", %{class: "eexcharts-tip-value"}, esc(value))
    ])
  end

  @doc false
  def tooltip_container(cfg, tips) do
    el(
      "div",
      %{
        class: tooltip_class(cfg.tooltip.theme),
        data_theme: tooltip_data_theme(cfg.tooltip.theme),
        style: style(font_size: "#{fmt(cfg.tooltip.style.font_size)}px")
      },
      tips
    )
  end

  # daisyUI selects its own themes with `data-theme`, so the daisy tooltip is
  # picked out by class and leaves the attribute off — that way the tooltip
  # inherits whichever daisyUI theme is active on an ancestor instead of
  # declaring one of its own.
  defp tooltip_class(:daisy), do: "eexcharts-tooltip eexcharts-tooltip-daisy"
  defp tooltip_class(_theme), do: "eexcharts-tooltip"

  defp tooltip_data_theme(:daisy), do: nil
  defp tooltip_data_theme(theme), do: theme

  # Structured data points (OHLC, ranges) format their own tooltip values.
  defp tooltip_value(cfg, v) do
    case cfg.chart.type do
      :candlestick -> Charts.Candlestick.tooltip_value(cfg, v)
      :box_plot -> Charts.BoxPlot.tooltip_value(cfg, v)
      :violin -> Charts.Violin.tooltip_value(cfg, v)
      :range_bar -> Charts.RangeBar.tooltip_value(cfg, v)
      t when t in [:scatter, :bubble] -> Charts.Scatter.tooltip_value(cfg, v)
      _ -> format_tooltip_y(cfg, point_y(v))
    end
  end

  # Tolerate `[x, y]` / `%{x:, y:}` data points on plain cartesian charts.
  defp point_y([_x, y | _]), do: y
  defp point_y(%{y: y}), do: y
  defp point_y(v), do: v

  @doc false
  def format_tooltip_x(cfg, title) do
    case cfg.tooltip.x_formatter do
      f when is_function(f, 1) -> to_string(f.(title))
      _ -> title
    end
  end

  @doc false
  def format_tooltip_y(cfg, v) do
    case cfg.tooltip.y_formatter do
      f when is_function(f, 1) -> to_string(f.(v))
      _ -> fmt_value(v)
    end
  end

  # ── Pie / donut ──────────────────────────────────────────────────────────

  defp render_pie(cfg, params, id) do
    {all_values, all_labels} = pie_values_labels(cfg, params)
    hidden = hidden_set(params)
    labels_t = Indexed.new(all_labels)

    {values, labels, indices} =
      all_values
      |> Enum.with_index()
      |> Enum.reject(fn {_v, i} -> MapSet.member?(hidden, i) end)
      |> Enum.map(fn {v, i} -> {v, Indexed.at(labels_t, i), i} end)
      |> Enum.reduce({[], [], []}, fn {v, lab, i}, {vs, ls, is} ->
        {[v | vs], [lab | ls], [i | is]}
      end)
      |> then(fn {vs, ls, is} -> {Enum.reverse(vs), Enum.reverse(ls), Enum.reverse(is)} end)

    w = if is_number(cfg.chart.width), do: cfg.chart.width, else: 600
    h = if is_number(cfg.chart.height), do: cfg.chart.height, else: 350

    title_h = if cfg.title.text, do: cfg.title.style.font_size + cfg.title.margin + 4, else: 0
    legend = Legend.measure(cfg, all_labels, w, h)

    {box_w, box_h} =
      case legend.position do
        :right -> {w - legend.w, h - title_h}
        pos when pos in [:bottom, :top] -> {w, h - title_h - legend.h}
        _ -> {w, h - title_h}
      end

    geo = Charts.Pie.geometry(cfg, values, labels, box_w, box_h, indices: indices)

    geo =
      case legend.position do
        :top -> %{geo | cy: geo.cy + title_h + legend.h}
        _ -> %{geo | cy: geo.cy + title_h}
      end

    l = %Layout{
      w: w,
      h: h,
      grid_x: 0,
      grid_y: title_h,
      grid_w: box_w,
      grid_h: box_h,
      legend: legend,
      title_h: title_h
    }

    pie_io = Charts.Pie.render(cfg, geo, on_click: params[:on_click])

    svg =
      svg_open(cfg, l, id, [
        background(cfg, l),
        title(cfg, l),
        pie_io,
        Legend.render(legend, cfg, l,
          hidden: hidden,
          on_click: params[:on_legend_click]
        )
      ])

    container(cfg, params, id, svg, pie_tooltips(cfg, geo))
  end

  defp pie_values_labels(cfg, params) do
    values =
      case params[:series] do
        [%{data: data} | _] -> data
        list when is_list(list) -> list
        _ -> []
      end

    values = Enum.filter(values, &is_number/1)

    labels =
      (params[:labels] || cfg.xaxis.categories || [])
      |> Enum.map(&to_string/1)

    labels =
      if length(labels) < length(values) do
        labels ++ Enum.map((length(labels) + 1)..length(values), &"series-#{&1}")
      else
        labels
      end

    {values, labels}
  end

  defp pie_tooltips(cfg, geo) do
    if cfg.tooltip.enabled do
      tips =
        Enum.map(geo.slices, fn s ->
          el("div", %{class: "eexcharts-tip", data_j: s.index, hidden: true}, [
            tooltip_row(s.color, s.label, format_tooltip_y(cfg, s.value))
          ])
        end)

      tooltip_container(cfg, tips)
    else
      []
    end
  end

  # ── Container ────────────────────────────────────────────────────────────

  # Static mode wants the bare `<svg>`: no wrapper div, no hook, no tooltip
  # HTML. The `data-j`/`data-cx`/`data-cy` hover-lookup attributes are emitted
  # unconditionally by the chart modules, so they are pruned from the tree here
  # instead of threading a flag through every one of them.
  @doc false
  def container(_cfg, %{static: true}, _id, svg, _tooltips) do
    EexCharts.SVG.drop_attrs(svg, ~w(data-j data-cx data-cy))
  end

  def container(cfg, params, id, svg, tooltips) do
    fixed? = cfg.chart.max_width != false and is_number(cfg.chart.width)
    max_w = if fixed?, do: "#{fmt(cfg.chart.width)}px"

    # ApexCharts reserves `parentHeightOffset` px below a fixed-size chart by
    # raising the host element's min-height; mirror it so a chart dropped into
    # an ApexCharts-shaped layout occupies the same box.
    min_h =
      if fixed? and is_number(cfg.chart.height) and cfg.chart.parent_height_offset > 0,
        do: "#{fmt(cfg.chart.height + cfg.chart.parent_height_offset)}px"

    el(
      "div",
      %{
        id: id,
        class: ["eexcharts", if(params[:class], do: [" ", to_string(params[:class])], else: [])],
        "phx-hook": if(params[:hook] == false, do: nil, else: "EexCharts"),
        "phx-update": "replace",
        data_push_hover: params[:push_hover] || nil,
        style: style(position: "relative", max_width: max_w, min_height: min_h)
      },
      [svg, tooltips]
    )
  end
end
