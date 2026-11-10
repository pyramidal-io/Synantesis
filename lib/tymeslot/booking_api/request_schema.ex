defmodule Tymeslot.BookingApi.RequestSchema do
  @moduledoc """
  The durable idempotency record of one booking created through the REST
  booking API (`Tymeslot.BookingApi.Idempotency`).

  The key is scoped to the credential, the booking page and the operation.
  `request_hash` is the hash of the request's canonical form, so a retry is
  recognised as the same request and a reuse with another payload is
  refused.

    * `pending`: a request holds the key until `locked_until`, under
      `claim_token`. A request that died holding it leaves it to be taken
      over once the lease is past.
    * `completed`: the booking transaction made `meeting_id` and marked the
      row in the same transaction.

  `id` is the booking's id in the API. It is not the meeting's uid, which
  is the booker's bearer capability for cancelling and rescheduling.
  """
  use Ecto.Schema

  @type state :: :pending | :completed

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          credential_id: integer() | nil,
          booking_page_id: integer() | nil,
          operation: String.t() | nil,
          idempotency_key: String.t() | nil,
          request_hash: binary() | nil,
          state: state() | nil,
          claim_token: binary() | nil,
          locked_until: DateTime.t() | nil,
          meeting_id: Ecto.UUID.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: false}

  schema "booking_api_requests" do
    field(:credential_id, :integer)
    field(:booking_page_id, :integer)
    field(:operation, :string)
    field(:idempotency_key, :string)
    field(:request_hash, :binary)
    field(:state, Ecto.Enum, values: [:pending, :completed])
    field(:claim_token, :binary, redact: true)
    field(:locked_until, :utc_datetime_usec)
    field(:meeting_id, :binary_id)

    timestamps(type: :utc_datetime_usec)
  end
end
