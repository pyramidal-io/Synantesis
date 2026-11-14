defmodule TymeslotWeb.BookingApi.Routes do
  @moduledoc """
  The REST booking API's routes (`Tymeslot.BookingApi`, docs/BOOKING_API.md),
  declared in `TymeslotWeb.Router` with `booking_api_routes()`, which
  `use TymeslotWeb, :router` imports. They live here to keep the router under
  the module size limit.

  Bearer credentials, no session or CSRF. 404 throughout while the API is
  turned off.
  """

  @doc """
  Declares the `/api/v1` scope in the router that calls it.
  """
  defmacro booking_api_routes do
    quote location: :keep do
      scope "/api/v1", TymeslotWeb.BookingApi do
        pipe_through [:api, TymeslotWeb.BookingApi.EnabledPlug, TymeslotWeb.BookingApi.AuthPlug]

        get "/credential", Controller, :credential
        get "/pages/:page_id/meeting-types", Controller, :meeting_types

        get "/pages/:page_id/meeting-types/:meeting_type_id/availability",
            Controller,
            :availability

        post "/pages/:page_id/bookings", Controller, :create_booking
        post "/pages/:page_id/bookings/resolve", Controller, :resolve_booking
        get "/pages/:page_id/bookings/:booking_id", Controller, :show_booking
        post "/pages/:page_id/bookings/:booking_id/cancel", Controller, :cancel_booking

        post "/pages/:page_id/bookings/:booking_id/reschedule",
             Controller,
             :reschedule_booking
      end
    end
  end
end
