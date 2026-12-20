defmodule PhoenixKitAI.Web.DatesTest do
  use PhoenixKitAI.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitAI.Web.Dates

  test "a moment is shown in the site's zone and formats, a viewer's own zone first" do
    {:ok, _} = Settings.update_setting("time_zone", "2")
    {:ok, _} = Settings.update_setting("date_format", "d.m.Y")
    {:ok, _} = Settings.update_setting("time_format", "H:i")

    at = ~U[2026-01-01 23:30:00Z]
    assert Dates.datetime(at, nil) == "02.01.2026 01:30"
    assert Dates.datetime(at, %{user_timezone: "-5"}) == "01.01.2026 18:30"
    assert Dates.clock(at, nil) == "01:30"
    assert Dates.datetime(nil, nil) == "—"

    # The viewer's midnight, as UTC.
    start = Dates.day_start(%{user_timezone: "2"})
    assert start.hour == 22 and start.minute == 0
  end
end
