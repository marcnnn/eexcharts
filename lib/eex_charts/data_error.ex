defmodule EexCharts.DataError do
  @moduledoc """
  Raised while rendering when the data cannot be drawn truthfully: an x
  value that is not a date on a datetime axis, more points than a layout can
  place without overlapping, and the like.

  `EexCharts.Renderer.render/1` rescues it and draws the message in place of
  the chart (see `EexCharts.Notice`), so a viewer sees why the chart is
  missing instead of a chart that misstates the data.
  """
  defexception [:message]
end
