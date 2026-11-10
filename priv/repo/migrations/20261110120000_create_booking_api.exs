defmodule Tymeslot.Repo.Migrations.CreateBookingApi do
  use Ecto.Migration

  # The references, indexes and check constraints are created with tables
  # this same migration creates: they hold no rows yet, so nothing that
  # already exists is locked or validated, and there is no contention to
  # avoid by building the indexes concurrently or validating later.
  # excellent_migrations:safety-assured-for-this-file column_reference_added
  # excellent_migrations:safety-assured-for-this-file index_not_concurrently
  # excellent_migrations:safety-assured-for-this-file check_constraint_added

  # The REST booking API (`Tymeslot.BookingApi`, docs/BOOKING_API.md). Both
  # tables are new and nothing outside the API reads them, so rolling the
  # application back leaves them unused rather than in the way.
  #
  # `booking_api_credentials` holds the operator-issued bearer credentials.
  # Each is bound to one owner and one of the owner's booking pages, and
  # lists the operations it may call. Only a SHA-256 hash of the token is
  # stored. A credential is revoked by stamping `revoked_at`, never deleted,
  # so the bookings it made stay attributed.
  #
  # `booking_api_requests` is the durable idempotency record of each booking
  # created through the API. A request claims its key (`pending`, with a
  # lease) before it books; the booking transaction itself marks the row
  # `completed` with the meeting it made, so a booking and its record commit
  # or roll back together. Its `id` is the booking's id in the API, which is
  # not the meeting's uid: the uid is the booker's bearer capability.
  def change do
    create table(:booking_api_credentials) do
      add(:user_id, references(:users, on_delete: :delete_all), null: false)
      add(:booking_page_id, references(:booking_pages, on_delete: :delete_all), null: false)
      add(:label, :string, null: false)
      add(:token_hash, :binary, null: false)
      add(:token_prefix, :string, null: false)
      add(:operations, {:array, :string}, null: false, default: [])
      add(:expires_at, :utc_datetime)
      add(:revoked_at, :utc_datetime)
      add(:last_used_at, :utc_datetime)

      timestamps(type: :utc_datetime)
    end

    create(unique_index(:booking_api_credentials, [:token_hash]))
    create(index(:booking_api_credentials, [:user_id]))
    create(index(:booking_api_credentials, [:booking_page_id]))

    create table(:booking_api_requests, primary_key: false) do
      add(:id, :binary_id, primary_key: true)

      add(:credential_id, references(:booking_api_credentials, on_delete: :delete_all),
        null: false
      )

      add(:booking_page_id, references(:booking_pages, on_delete: :delete_all), null: false)
      add(:operation, :string, null: false)
      add(:idempotency_key, :string, null: false)
      add(:request_hash, :binary, null: false)
      add(:state, :string, null: false)
      add(:claim_token, :binary)
      add(:locked_until, :utc_datetime_usec)
      add(:meeting_id, references(:meetings, type: :binary_id, on_delete: :delete_all))

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(
        :booking_api_requests,
        [:credential_id, :booking_page_id, :operation, :idempotency_key],
        name: :booking_api_requests_key_index
      )
    )

    create(index(:booking_api_requests, [:meeting_id]))
    create(index(:booking_api_requests, [:booking_page_id]))

    create(
      constraint(:booking_api_requests, :booking_api_requests_state,
        check: "state IN ('pending', 'completed')"
      )
    )

    create(
      constraint(:booking_api_requests, :booking_api_requests_completed_has_meeting,
        check: "state <> 'completed' OR meeting_id IS NOT NULL"
      )
    )
  end
end
