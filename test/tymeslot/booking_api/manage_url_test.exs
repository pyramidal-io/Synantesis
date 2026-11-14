defmodule Tymeslot.BookingApi.ManageUrlTest do
  use ExUnit.Case, async: true

  @moduletag :bookings

  alias Tymeslot.BookingApi.ManageUrl

  @field "SYNANTESIS_BOOKING_API_MANAGE_URL"

  test "nil is no manage URL" do
    assert ManageUrl.parse(nil, @field) == {:ok, nil}
  end

  test "an https URL is read as given, trimmed" do
    assert ManageUrl.parse(" https://agent.example/manage ", @field) ==
             {:ok, "https://agent.example/manage"}
  end

  test "parse!/2, which the boot uses, raises naming the variable" do
    assert_raise ArgumentError,
                 ~r/^SYNANTESIS_BOOKING_API_MANAGE_URL must be an absolute https/,
                 fn ->
                   ManageUrl.parse!("http://agent.example/manage", @field)
                 end
  end

  test "the reserved query names are the booker's link's" do
    assert ManageUrl.reserved_params() == ["capability", "intent"]
  end

  test "refuses a query it cannot read, and a reserved name however it is written" do
    assert {:error, "#{@field} has a malformed query"} =
             ManageUrl.parse("https://agent.example/manage?a=%zz", @field)

    assert {:error, "#{@field} must not use the query names capability"} =
             ManageUrl.parse("https://agent.example/manage?capabilit%79=1", @field)
  end
end
