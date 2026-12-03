defmodule EexCharts.Charts.BoxPlot do
  @moduledoc """
  Box plot series rendering, ported from ApexCharts
  `src/charts/BoxCandlestick.js`.

  Data shape: `[[min, q1, median, q3, max], ...]` or
  `[%{x: label, y: [min, q1, median, q3, max]}, ...]` (categories come from
  the x-axis). Multiple series sit side-by-side in each category slot like
  grouped columns.

  The box spans `q1`..`q3` and is split in two fills at the median: the lower
  half (`q1`..`median`) uses `plot_options.box_plot.colors.lower`, the upper
  half (`median`..`q3`) uses `colors.upper`. A median line runs across the box;
  whiskers extend `min`..`q1` and `q3`..`max` as vertical lines with
  horizontal end caps. All outlines use `stroke` (`#24292e` default).

  ## Raw observations

  A point can also carry the raw observations and let the chart compute the
  summary (`EexCharts.Stats.summary/2`: type-7 quartiles, Tukey whiskers):

      %{x: "A", observations: [12, 15, 9, 31, ...]}   # always raw
      %{x: "A", y: [12, 15, 9, 31, 14, 18]}           # raw: not exactly 5 values

  `observations:` is the unambiguous form. A `y:` list is read as raw
  observations whenever it does not hold exactly five numbers; exactly five
  numbers stay a precomputed `[min, q1, median, q3, max]`, so a sample of
  exactly five observations must use `observations:`. Bare lists keep their
  precomputed meaning.

  For raw points the whiskers end at the most extreme observations within
  `plot_options.box_plot.whisker` (default `1.5`) times the IQR of the box;
  observations beyond are outliers, drawn as hollow circles (radius 3) in the
  stroke color and listed in the tooltip.
  """

  import EexCharts.SVG

  alias EexCharts.{Layout, Stats}

  @doc "Renders box plot series into the cartesian grid."
  def render(cfg, series, %Layout{} = l, opts \\ []) do
    on_click = opts[:on_click]
    colors = cfg.plot_options.box_plot.colors
    stroke_w = cfg.stroke.width

    n_series = max(length(series), 1)
    # ApexCharts reserves one bar's width at the left of the plot; Layout works
    # the resulting division out (see `Layout.grouped_slot/5`).
    slot = l.bar_slot || l.grid_w / l.n
    origin = l.bar_origin || l.grid_x
    bar_w = slot / max(n_series, 1) * pct(cfg.plot_options.bar.column_width) / 100

    series
    |> Enum.with_index()
    |> Enum.map(fn {s, pos_i} ->
      stroke = stroke_color(cfg, s.index) || "#24292e"

      elements =
        s.data
        |> Enum.with_index()
        |> Enum.flat_map(fn {p, j} ->
          case five(p, cfg) do
            [mn, q1, med, q3, mx] ->
              group_x = origin + slot * j + (slot - bar_w * n_series) / 2
              x = group_x + bar_w * pos_i
              cx = x + bar_w / 2

              y_mn = Layout.y_for(l, clamp(l, mn))
              y_q1 = Layout.y_for(l, clamp(l, q1))
              y_med = Layout.y_for(l, clamp(l, med))
              y_q3 = Layout.y_for(l, clamp(l, q3))
              y_mx = Layout.y_for(l, clamp(l, mx))

              cap_l = x + bar_w / 4
              cap_r = x + bar_w - bar_w / 4

              base = %{data_j: j, stroke: stroke, stroke_width: max(stroke_w, 1)}
              base = click(base, on_click, j, s.index)

              lower_box =
                el(
                  "rect",
                  Map.merge(base, %{
                    class: "eexcharts-boxplot-lower",
                    x: x,
                    y: min(y_med, y_q1),
                    width: bar_w,
                    height: abs(y_q1 - y_med),
                    fill: colors.lower,
                    fill_opacity: cfg.fill.opacity
                  })
                )

              upper_box =
                el(
                  "rect",
                  Map.merge(base, %{
                    class: "eexcharts-boxplot-upper",
                    x: x,
                    y: min(y_q3, y_med),
                    width: bar_w,
                    height: abs(y_med - y_q3),
                    fill: colors.upper,
                    fill_opacity: cfg.fill.opacity
                  })
                )

              median_line =
                el("line", Map.merge(base, %{x1: x, x2: x + bar_w, y1: y_med, y2: y_med}))

              lower_whisker =
                el("line", Map.merge(base, %{x1: cx, x2: cx, y1: y_q1, y2: y_mn}))

              lower_cap =
                el("line", Map.merge(base, %{x1: cap_l, x2: cap_r, y1: y_mn, y2: y_mn}))

              upper_whisker =
                el("line", Map.merge(base, %{x1: cx, x2: cx, y1: y_q3, y2: y_mx}))

              upper_cap =
                el("line", Map.merge(base, %{x1: cap_l, x2: cap_r, y1: y_mx, y2: y_mx}))

              outliers =
                Enum.map(outliers(p, cfg), fn v ->
                  el("circle", %{
                    class: "eexcharts-boxplot-outlier",
                    data_j: j,
                    cx: cx,
                    cy: Layout.y_for(l, clamp(l, v)),
                    r: 3,
                    fill: "none",
                    stroke: stroke,
                    stroke_width: max(stroke_w, 1)
                  })
                end)

              [
                lower_whisker,
                lower_cap,
                upper_whisker,
                upper_cap,
                lower_box,
                upper_box,
                median_line,
                outliers
              ]

            nil ->
              []
          end
        end)

      el("g", %{class: "eexcharts-series"}, elements)
    end)
  end

  @doc "Returns `{y_min, y_max}` across all five-number summaries and outliers."
  def data_range(series) do
    values =
      series
      |> Enum.flat_map(& &1.data)
      |> Enum.flat_map(fn p -> (five(p, nil) || []) ++ outliers(p, nil) end)
      |> Enum.filter(&is_number/1)

    case values do
      [] -> {nil, nil}
      _ -> Enum.min_max(values)
    end
  end

  @doc "Formats one box data point for the tooltip."
  def tooltip_value(cfg, v) do
    case five(v, cfg) do
      [mn, q1, med, q3, mx] ->
        out =
          case outliers(v, cfg) do
            [] -> ""
            vs -> " Outliers: " <> Enum.map_join(vs, ", ", &fmt_num(cfg, &1))
          end

        "Min: #{fmt_num(cfg, mn)} Q1: #{fmt_num(cfg, q1)} Median: #{fmt_num(cfg, med)} " <>
          "Q3: #{fmt_num(cfg, q3)} Max: #{fmt_num(cfg, mx)}" <> out

      nil ->
        ""
    end
  end

  defp five(p, cfg) do
    case raw_summary(p, cfg) do
      :not_raw -> precomputed(p)
      nil -> nil
      s -> [s.lower, s.q1, s.median, s.q3, s.upper]
    end
  end

  defp precomputed(%{y: [mn, q1, med, q3, mx]}), do: [mn, q1, med, q3, mx]
  defp precomputed([mn, q1, med, q3, mx | _]), do: [mn, q1, med, q3, mx]
  defp precomputed(_), do: nil

  defp outliers(p, cfg) do
    case raw_summary(p, cfg) do
      %{outliers: outliers} -> outliers
      _ -> []
    end
  end

  # `:not_raw` for precomputed points; `nil` for raw points without numbers.
  defp raw_summary(%{observations: obs}, cfg) when is_list(obs), do: summarize(obs, cfg)
  defp raw_summary(%{y: [_, _, _, _, _]}, _cfg), do: :not_raw
  defp raw_summary(%{y: obs}, cfg) when is_list(obs), do: summarize(obs, cfg)
  defp raw_summary(_p, _cfg), do: :not_raw

  # `data_range/1` has no config and passes `nil`: whiskers plus outliers
  # always span every observation, so the fence multiple cannot move the range.
  defp summarize(obs, cfg) do
    whisker = if cfg, do: Map.get(cfg.plot_options.box_plot, :whisker, 1.5), else: 1.5
    Stats.summary(obs, whisker: whisker)
  end

  defp clamp(l, v), do: v |> max(l.scale.nice_min) |> min(l.scale.nice_max)

  # ApexCharts indexes `stroke.colors` by series, so each box can be outlined
  # in its own series color.
  defp stroke_color(cfg, i) do
    case cfg.stroke.colors do
      nil -> nil
      [] -> nil
      colors when is_list(colors) -> Enum.at(colors, rem(i, length(colors)))
      color -> color
    end
  end

  defp fmt_num(cfg, n) do
    case cfg.tooltip.y_formatter do
      f when is_function(f, 1) -> to_string(f.(n))
      _ -> fmt_value(n)
    end
  end

  defp click(attrs, nil, _j, _series), do: attrs

  defp click(attrs, on_click, j, series) do
    Map.merge(attrs, %{
      "phx-click" => on_click,
      "phx-value-index" => j,
      "phx-value-series" => series,
      cursor: "pointer"
    })
  end

  defp pct(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> 70
    end
  end

  defp pct(value) when is_number(value), do: value
end
