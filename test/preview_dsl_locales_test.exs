defmodule AshDispatch.PreviewDslLocalesTest do
  @moduledoc """
  Locales declared on a DSL event, and not on its channel, reach the
  catalogue. The cascade is channel > event > resource, as in
  `AshDispatch.Introspection`. `Preview.events/0` read the channels as the
  DSL stored them and answered `locales: []` for such an event.
  """
  use AshDispatch.Test.PreviewCase, async: false

  alias AshDispatch.Preview

  @moduletag :capture_log

  test "a channel without locales inherits the event's" do
    [row] = Enum.filter(Preview.events(), &(&1.event_id == "booking.localized"))

    assert row.locales == ["sv", "en"]
    assert row.channel.locales == ["sv", "en"]
  end

  test "an event that declares no locales still lists none" do
    [row] = Enum.filter(Preview.events(), &(&1.event_id == "booking.confirmed"))

    assert row.locales == []
  end
end
