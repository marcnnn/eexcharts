defmodule EexCharts.Notice do
  @moduledoc """
  The placeholder drawn instead of a chart whose data cannot be shown
  correctly (see `EexCharts.DataError`): a box the size of the chart with the
  reason centred in it.

  It keeps the chart's id, size and container, so a LiveView page does not
  reflow, and the next render with valid data simply replaces it.
  """

  import EexCharts.SVG

  require Logger

  alias EexCharts.{Config, Renderer}

  @doc "Renders `message` in place of the chart described by `params`."
  def render(params, message) do
    id = params[:id] || "eexcharts"
    Logger.warning("eexcharts #{id}: #{message}")

    cfg = config(params)
    w = if is_number(cfg.chart.width), do: cfg.chart.width, else: 600
    h = if is_number(cfg.chart.height), do: cfg.chart.height, else: 350
    l = %{w: w, h: h}

    svg =
      el(
        "svg",
        %{
          id: "#{id}-svg",
          viewBox: "0 0 #{fmt(w)} #{fmt(h)}",
          xmlns: "http://www.w3.org/2000/svg",
          class: "eexcharts-svg eexcharts-notice",
          role: "img",
          aria_label: message,
          font_family: cfg.chart.font_family,
          style: style(width: "100%", height: "auto", display: "block")
        },
        [
          Renderer.background(cfg, l),
          el(
            "text",
            %{
              class: "eexcharts-notice-text",
              x: w / 2,
              y: h / 2,
              text_anchor: "middle",
              dominant_baseline: "central",
              fill: cfg.chart.fore_color,
              font_size: 14
            },
            esc(message)
          )
        ]
      )

    Renderer.container(cfg, params, id, svg, [])
  end

  # The chart's own options size and colour the notice. If those cannot even
  # be read (the options are what is broken), fall back to the defaults.
  defp config(params) do
    opts =
      (params[:options] || %{})
      |> then(&if(is_map(&1), do: &1, else: %{}))
      |> Map.drop([:trellis])
      |> Config.deep_merge(%{
        chart:
          Map.reject(%{width: params[:width], height: params[:height]}, fn {_, v} -> is_nil(v) end)
      })

    Config.build(params[:type] || :line, opts)
  rescue
    _ -> Config.build(:line, %{})
  end
end
