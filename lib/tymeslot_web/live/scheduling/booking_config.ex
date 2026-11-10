defmodule TymeslotWeb.Live.Scheduling.BookingConfig do
  @moduledoc """
  Booking form field configuration shared across all scheduling handlers and themes.

  The booking field spec used by `InputProcessor.validate_form/2`. Its single
  source of truth is `Tymeslot.Bookings.BookerFields`, which the REST booking
  API validates against too; add a new booking field (e.g. phone, company)
  there, and every validation, sanitisation and form-validity check picks it
  up.
  """

  alias Tymeslot.Bookings.BookerFields

  @typedoc "A single booking field specification entry."
  @type field_spec_entry :: BookerFields.spec_entry()

  @doc """
  Returns the booking field spec for use with `InputProcessor.validate_form/2`.
  """
  @spec booking_field_spec() :: [field_spec_entry()]
  def booking_field_spec, do: BookerFields.spec()
end
