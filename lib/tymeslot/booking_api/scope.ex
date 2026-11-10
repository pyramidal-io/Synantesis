defmodule Tymeslot.BookingApi.Scope do
  @moduledoc """
  What one authenticated request to the REST booking API may reach
  (`Tymeslot.BookingApi.authenticate/1`): its credential, the booking page
  the credential is bound to, and the page owner's profile with its user.
  """

  alias Tymeslot.BookingApi.CredentialSchema
  alias Tymeslot.BookingPages.BookingPageSchema
  alias Tymeslot.Profiles.ProfileSchema

  @enforce_keys [:credential, :page, :profile]
  defstruct [:credential, :page, :profile]

  @type t :: %__MODULE__{
          credential: CredentialSchema.t(),
          page: BookingPageSchema.t(),
          profile: ProfileSchema.t()
        }

  @doc "The id of the page owner, whose schedule and bookings the scope reaches."
  @spec owner_id(t()) :: integer()
  def owner_id(%__MODULE__{credential: %CredentialSchema{user_id: user_id}}), do: user_id
end
