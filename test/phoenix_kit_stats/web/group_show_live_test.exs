defmodule PhoenixKitStats.Web.GroupShowLiveTest do
  use PhoenixKitStats.LiveCase

  alias PhoenixKitStats.Groups
  alias PhoenixKitStats.Metrics

  setup do
    Application.put_env(:phoenix_kit_stats, :data_dir, System.tmp_dir!())
    :ok
  end

  defp unique_port, do: 22_000 + System.unique_integer([:positive, :monotonic])

  test "renders the collector endpoint and an empty-metrics state", %{conn: conn} do
    port = unique_port()
    {:ok, group} = Groups.create_group(%{name: "Server 1", key: "server1", port: port})

    conn = put_test_scope(conn, fake_scope())
    {:ok, _view, html} = live(conn, "/en/admin/stats/groups/#{group.uuid}")

    assert html =~ "Server 1"
    assert html =~ to_string(port)
    assert html =~ "No metrics recorded yet"
  end

  test "update_chart falls back to current values on invalid params", %{conn: conn} do
    port = unique_port()
    {:ok, group} = Groups.create_group(%{name: "Server 1", key: "server1b", port: port})

    # Seed one metric via the Graphite port so the chart form renders.
    ts = System.system_time(:second)
    {:ok, socket} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "demo.metric 42 #{ts}\n")
    :gen_tcp.close(socket)

    # Ingest is async — poll until the series is visible.
    assert wait_until(fn -> match?({:ok, [_ | _]}, Metrics.list_metric_names(group)) end)

    conn = put_test_scope(conn, fake_scope())
    {:ok, view, html} = live(conn, "/en/admin/stats/groups/#{group.uuid}")
    assert html =~ "demo.metric"

    # Client-controlled event params must never crash the LiveView: unknown
    # bucket/agg/range values keep the current selection instead of raising.
    html =
      render_click(view, "update_chart", %{
        "metric" => "demo.metric",
        "bucket" => "999x",
        "agg" => "bogus_agg_zzz",
        "range" => "not-a-number"
      })

    assert html =~ "Server 1"
    # The defaults are still the selected options — invalid values ignored.
    assert selected_option(view, ~s{select[name="bucket"]}) =~ "5 minutes"
    assert selected_option(view, ~s{select[name="agg"]}) =~ "Average"
    assert selected_option(view, ~s{select[name="range"]}) =~ "Last 24 hours"
    assert selected_option(view, ~s{select[name="metric"]}) =~ "demo.metric"

    # Well-formed but not offered by the form: a metric that was never
    # recorded, an integer range outside the options (an unbounded window),
    # and a non-string value from a hand-crafted event.
    render_click(view, "update_chart", %{
      "metric" => "never.recorded",
      "bucket" => ["1m"],
      "agg" => %{"x" => "sum"},
      "range" => "999999999999"
    })

    assert selected_option(view, ~s{select[name="metric"]}) =~ "demo.metric"
    assert selected_option(view, ~s{select[name="bucket"]}) =~ "5 minutes"
    assert selected_option(view, ~s{select[name="agg"]}) =~ "Average"
    assert selected_option(view, ~s{select[name="range"]}) =~ "Last 24 hours"

    # Valid values are still applied.
    render_click(view, "update_chart", %{"bucket" => "1h", "agg" => "max", "range" => "3600"})

    assert selected_option(view, ~s{select[name="bucket"]}) =~ "1 hour"
    assert selected_option(view, ~s{select[name="agg"]}) =~ "Max"
    assert selected_option(view, ~s{select[name="range"]}) =~ "Last hour"
  end

  defp selected_option(view, selector) do
    view |> element(selector <> " option[selected]") |> render()
  end

  defp wait_until(fun, attempts \\ 20)
  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(50)
      wait_until(fun, attempts - 1)
    end
  end

  test "redirects with a flash for an unknown group", %{conn: conn} do
    conn = put_test_scope(conn, fake_scope())

    assert {:error, {:live_redirect, %{to: to}}} =
             live(conn, "/en/admin/stats/groups/#{Ecto.UUID.generate()}")

    assert to =~ "/stats/groups"
  end
end
