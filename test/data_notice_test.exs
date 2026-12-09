defmodule EexCharts.DataNoticeTest do
  @moduledoc """
  Data that cannot be drawn correctly renders a notice in place of the chart
  (`EexCharts.DataError`); option counts that only set a resolution are
  clamped (`EexCharts.Limits`); degenerate input no longer raises.

  Each case reproduced a crash, a runaway allocation or a misleading chart
  before its fix.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  defp svg(params) do
    params |> EexCharts.Renderer.render() |> EexCharts.SVG.to_iodata() |> IO.iodata_to_binary()
  end

  # Renders under a heap ceiling and a deadline, so a regression fails the
  # test instead of taking the VM down with it.
  defp bounded(params) do
    task =
      Task.async(fn ->
        Process.flag(:max_heap_size, %{size: 32_000_000, kill: true, error_logger: false})
        svg(params)
      end)

    Task.await(task, 10_000)
  end

  defp notice?(out), do: out =~ "eexcharts-notice"

  # A single path `n` levels deep.
  defp chain(n) do
    Enum.reduce(n..1//-1, nil, fn
      i, nil -> %{x: "n#{i}", y: 1}
      i, child -> %{x: "n#{i}", children: [child]}
    end)
  end

  defp notice(params) do
    {out, log} = with_log(fn -> bounded(params) end)
    assert notice?(out), "expected a notice, got a chart"
    assert log =~ "eexcharts"
    out
  end

  describe "notices" do
    test "an x value that is not a date on a datetime axis" do
      for x <- [true, %{a: 1}, [1, 2], "not a date"] do
        out =
          notice(%{
            id: "c",
            series: [%{name: "a", data: [%{x: x, y: 1}, %{x: 1_700_000_000_000, y: 2}]}],
            options: %{xaxis: %{type: :datetime}}
          })

        assert out =~ "is not a date or timestamp"
      end
    end

    test "category names as x stay fine on a category axis" do
      out =
        bounded(%{id: "c", series: [%{name: "a", data: [%{x: "Mon", y: 1}, %{x: "Tue", y: 2}]}]})

      refute notice?(out)
    end

    test "keeps the chart's id and size and escapes the message" do
      {out, _log} =
        with_log(fn ->
          svg(%{
            id: "rev",
            width: 420,
            height: 210,
            series: [%{name: "a", data: [%{x: "<b>", y: 1}]}],
            options: %{xaxis: %{type: :datetime}}
          })
        end)

      assert out =~ ~s(id="rev")
      assert out =~ ~s(viewBox="0 0 420 210")
      assert out =~ "&quot;&lt;b&gt;&quot; is not a date"
      refute out =~ "<b>"
    end

    test "static output is a bare svg" do
      {out, _log} =
        with_log(fn ->
          EexCharts.to_svg("c", :line, [%{name: "a", data: [%{x: true, y: 1}]}],
            options: %{xaxis: %{type: :datetime}}
          )
        end)

      assert out =~ ~r/\A<svg/
      assert out =~ "eexcharts-notice"
    end

    test "a waffle with more cells than can be drawn" do
      out =
        notice(%{
          id: "c",
          type: :waffle,
          series: [50],
          options: %{plot_options: %{unit: %{rows: 100_000, columns: 100_000}}}
        })

      assert out =~ "waffle: 100000 x 100000 cells"
    end

    test "a 50 x 50 waffle still draws" do
      out =
        bounded(%{
          id: "c",
          type: :waffle,
          series: [50],
          options: %{plot_options: %{unit: %{rows: 50, columns: 50}}}
        })

      refute notice?(out)
    end

    test "a level meter with more segments than can be drawn" do
      notice(%{
        id: "c",
        type: :level_meter,
        series: [%{name: "a", data: [3]}],
        options: %{plot_options: %{level_meter: %{segments: 100_000_000}}}
      })
    end

    test "a beeswarm too crowded to fit the plot" do
      out =
        notice(%{
          id: "c",
          type: :unit,
          series: [%{name: "a", data: List.duplicate(5, 800)}],
          options: %{plot_options: %{unit: %{layout: :beeswarm}}}
        })

      assert out =~ "too many points share an x value"
    end

    test "a beeswarm with more points than can be placed" do
      notice(%{
        id: "c",
        type: :unit,
        series: [%{name: "a", data: Enum.map(1..5001, &rem(&1 * 7919, 1000))}],
        options: %{plot_options: %{unit: %{layout: :beeswarm}}}
      })
    end

    test "values or options at the float limit" do
      notice(%{
        id: "c",
        type: :scatter,
        series: [%{name: "a", data: [[0, 1], [100, 5]]}],
        options: %{xaxis: %{max: -1.0e308, range: 1.0e308}}
      })

      out =
        notice(%{
          id: "c",
          type: :box_plot,
          series: [%{name: "a", data: [%{x: "a", y: [1.0e100, -1.0e100, 0, 5]}]}],
          options: %{plot_options: %{box_plot: %{whisker: 1.0e300}}}
        })

      assert out =~ "out of the drawable range"
    end

    test "a histogram bin width that gives too many or collapsed bins" do
      for {w, msg} <- [{1.0e-6, "more than"}, {1.0e-300, "bin"}] do
        out =
          notice(%{
            id: "c",
            type: :histogram,
            series: [%{name: "a", data: [1, 2, 3]}],
            options: %{plot_options: %{histogram: %{bin_width: w}}}
          })

        assert out =~ msg
      end
    end

    test "a hierarchy nested deeper than can be drawn" do
      for type <- [:sunburst, :treemap] do
        out = notice(%{id: "c", type: type, series: [%{name: "s", data: [chain(3000)]}]})
        assert out =~ "nested more than"
      end
    end

    test "a hierarchy at the depth limit still draws" do
      depth = EexCharts.Limits.hierarchy_depth()

      for type <- [:sunburst, :treemap] do
        out = bounded(%{id: "c", type: type, series: [%{name: "s", data: [chain(depth)]}]})
        refute notice?(out)
      end
    end
  end

  describe "beeswarm layout" do
    test "a crowded but fitting column is laid out without overlap" do
      offsets = EexCharts.Charts.Unit.swarm(List.duplicate(10.0, 200), 4)
      sorted = Enum.sort(offsets)

      assert sorted
             |> Enum.chunk_every(2, 1, :discard)
             |> Enum.all?(fn [a, b] -> b - a >= 4 - 1.0e-3 end)

      assert Enum.max(Enum.map(offsets, &abs/1)) <= 100 * 4
    end
  end

  describe "clamped counts" do
    defp x_ticks(out), do: length(Regex.scan(~r/class="eexcharts-xaxis-label"/, out))

    test "a forced x step or tick amount on a numeric x-axis" do
      for xaxis <- [%{step_size: 1}, %{tick_amount: 100_000_000}] do
        out =
          bounded(%{
            id: "c",
            type: :scatter,
            series: [%{name: "a", data: [[0, 1], [1.0e9, 2]]}],
            options: %{xaxis: xaxis}
          })

        assert x_ticks(out) in 1..(EexCharts.Limits.axis_intervals() + 1)
      end
    end

    test "violin density points" do
      bounded(%{
        id: "c",
        type: :violin,
        series: [%{name: "a", data: [%{x: "a", y: [1, 2, 3, 4, 5]}]}],
        options: %{plot_options: %{violin: %{points: 100_000_000}}}
      })
    end

    test "gauge major and minor ticks" do
      for ticks <- [%{amount: 100_000_000}, %{minor: %{amount: 100_000}}] do
        bounded(%{
          id: "c",
          type: :gauge,
          series: [50],
          options: %{plot_options: %{gauge: %{ticks: ticks}}}
        })
      end
    end

    test "a forced x step or tick amount on a numeric heatmap x-axis" do
      for xaxis <- [%{step_size: 1.0e-6}, %{tick_amount: 1.0e9}] do
        out =
          bounded(%{
            id: "c",
            type: :heatmap,
            series: [%{name: "a", data: [%{x: 1, y: 2}, %{x: 100, y: 3}]}],
            options: %{xaxis: Map.put(xaxis, :type, :numeric)}
          })

        refute notice?(out)
      end
    end

    test "heatmap row groups larger than the row count" do
      out =
        bounded(%{
          id: "c",
          type: :heatmap,
          series: [%{name: "a", data: [1, 2]}],
          options: %{plot_options: %{heatmap: %{row_groups: [%{name: "g", rows: 10_000_000}]}}}
        })

      assert out =~ ">g<"
    end

    test "a forced y step over a huge range" do
      x = 9_007_199_254_000_001
      series = for i <- 1..8, do: %{name: "s#{i}", data: [0, x]}
      yaxis = for _ <- 1..8, do: %{step_size: 1}

      {us, out} =
        :timer.tc(fn -> bounded(%{id: "c", series: series, options: %{yaxis: yaxis}}) end)

      refute notice?(out)
      assert us < 1_000_000
    end

    test "y-axis decimals_in_float" do
      out =
        bounded(%{
          id: "c",
          series: [[1.5, 2.25]],
          options: %{yaxis: %{decimals_in_float: 300}}
        })

      refute notice?(out)
    end
  end

  describe "degenerate input no longer raises" do
    test "an empty palette falls back to the default one" do
      out = bounded(%{id: "c", type: :bar, series: [[1, 2]], options: %{colors: []}})
      assert out =~ ~s(fill="#008FFB")
    end

    test "bar-family charts without a visible series" do
      for type <- [:bar, :funnel, :pyramid, :candlestick, :box_plot] do
        bounded(%{id: "c", type: type, series: []})
      end

      bounded(%{id: "c", type: :bar, series: [[1, 2]], hidden_series: [0]})
    end

    test "a negative box-plot column width" do
      bounded(%{
        id: "c",
        type: :box_plot,
        series: [%{name: "a", data: [%{x: "a", y: [1, 2, 3, 4, 5]}]}],
        options: %{plot_options: %{bar: %{column_width: -100}}}
      })
    end

    test "a violin bandwidth or cut at the float limits" do
      for violin <- [%{bandwidth: 1.0e-300}, %{cut: 1.0e300}] do
        out =
          bounded(%{
            id: "c",
            type: :violin,
            series: [%{name: "a", data: [%{x: "a", y: [1, 2, 3]}]}],
            options: %{plot_options: %{violin: violin}}
          })

        refute notice?(out)
      end
    end

    test "deeply nested var() fallbacks resolve in bounded time" do
      nested = String.duplicate("var(--a,", 8000) <> "red" <> String.duplicate(")", 8000)
      {us, _} = :timer.tc(fn -> EexCharts.Color.resolve_vars(nested) end)
      assert us < 1_000_000
      assert EexCharts.Color.resolve_vars("var(--a, var(--b, #fff))") == "#fff"
    end

    test "a PDF opacity past the float range" do
      big = Integer.pow(10, 400)

      tree =
        EexCharts.SVG.el("svg", %{viewBox: "0 0 10 10", width: 10, height: 10}, [
          EexCharts.SVG.el("rect", %{x: 0, y: 0, width: 5, height: 5, fill: "#000", opacity: big})
        ])

      assert is_list(EexCharts.PDF.Ops.build(tree, 0, 0, 1))
    end
  end
end
