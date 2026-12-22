defmodule PhoenixKitAI.Web.Dates do
  @moduledoc """
  Dates and times on the module's pages, by core's settings: in the
  viewer's time zone (their own, else the site's `time_zone`), written in
  the site's `date_format` (or the viewer's country format) and
  `time_format`. Never `Calendar.strftime/2` on a UTC value for a page.
  """

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.TimeZone

  @doc "A moment as the viewer reads it: date and time. `viewer`: a scope, a user or nil."
  def datetime(nil, _viewer), do: "—"

  def datetime(at, viewer) do
    local = local(at, viewer)
    date(local) <> " " <> time(local)
  end

  @doc "Shorter, for a list: the time alone when it is the viewer's today, else the date."
  def short(nil, _viewer), do: "—"

  def short(at, viewer) do
    local = local(at, viewer)
    today = TimeZone.local_date(DateTime.utc_now(), TimeZone.for_viewer(viewer))

    if DateTime.to_date(local) == today, do: time(local), else: date(local)
  end

  @doc "The time of day alone, in the viewer's zone and the site's time format."
  def clock(at, viewer), do: time(local(at, viewer))

  @doc "Midnight of the viewer's today, as a UTC `DateTime`."
  def day_start(viewer), do: TimeZone.day_start(TimeZone.for_viewer(viewer))

  defp local(%NaiveDateTime{} = at, viewer),
    do: local(DateTime.from_naive!(at, "Etc/UTC"), viewer)

  defp local(%DateTime{} = at, viewer), do: TimeZone.shift(at, TimeZone.for_viewer(viewer))

  defp date(local) do
    UtilsDate.format_date(
      local,
      UtilsDate.viewer_date_format(Settings.get_setting_cached("date_format", "Y-m-d"))
    )
  end

  defp time(local),
    do: UtilsDate.format_time(local, Settings.get_setting_cached("time_format", "H:i"))
end
