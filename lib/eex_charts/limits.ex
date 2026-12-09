defmodule EexCharts.Limits do
  @moduledoc """
  Upper bounds on how many things an option can make a chart draw.

  Options often come from saved dashboards or form input, and some of them
  are counts: ticks on an axis, sample points of a density, segments of a
  meter. An absurd count (a hundred million ticks) would otherwise run the
  render out of memory. Counts that only set a resolution are clamped here;
  a count that changes what the chart says (the cells of a waffle) is
  reported with an `EexCharts.DataError` instead.
  """

  @doc "Intervals on a value axis (forced `tick_amount` or `step_size`)."
  def axis_intervals, do: 500

  @doc "Sample points of a violin's density curve."
  def density_points, do: 1000

  @doc "Ticks around a gauge, major times minor."
  def gauge_ticks, do: 1000

  @doc "Segments of one level-meter row."
  def meter_segments, do: 500

  @doc "Cells of a waffle chart (`rows * columns`)."
  def waffle_cells, do: 10_000

  @doc "Points of a beeswarm, over all visible series."
  def swarm_points, do: 5000

  @doc "Levels of a hierarchy (sunburst rings, nested treemap groups)."
  def hierarchy_depth, do: 32

  @doc "Bins of a histogram."
  def histogram_bins, do: 1000

  @doc "Nested `var()` fallbacks resolved for static output."
  def var_depth, do: 16

  @doc "Decimal places a formatter is asked for."
  def decimals, do: 20

  @doc """
  `value` as an integer count in `min..max`; anything that is not a number
  becomes `default`.
  """
  def count(value, max, default, min \\ 0)

  def count(value, max, _default, min) when is_number(value),
    do: value |> round() |> max(min) |> min(max)

  def count(_value, _max, default, _min), do: default
end
