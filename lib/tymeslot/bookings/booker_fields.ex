defmodule Tymeslot.Bookings.BookerFields do
  @moduledoc """
  The booker's own fields on a booking (name, email and an optional
  message), as `Tymeslot.Security.InputProcessor.validate_form/2` checks
  them.

  The single source of truth for every booking path: the booking page's form
  (`TymeslotWeb.Live.Scheduling.BookingConfig`) and the REST booking API
  (`Tymeslot.BookingApi.BookingRequest`) validate the same fields by the
  same rules. A new booker field (a phone, a company) is added here.
  """

  @spec_entries [
    {"name", :name},
    {"email", :email},
    {"message", :message, [required: false, min_length: 0]}
  ]

  @typedoc "A single booker field specification entry."
  @type spec_entry :: {String.t(), atom()} | {String.t(), atom(), keyword()}

  @doc "The field spec for `InputProcessor.validate_form/2`."
  @spec spec() :: [spec_entry()]
  def spec, do: @spec_entries
end
