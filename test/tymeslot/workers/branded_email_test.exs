defmodule Tymeslot.Workers.BrandedEmailTest do
  @moduledoc """
  A booking's mail under the brand it was made under (`Tymeslot.Brands`),
  as the email jobs send it: the brand's verified sender in `From`, the
  other party still in `Reply-To`, and the booker's links on the brand's
  host; held, never sent under the instance's identity, while the brand
  cannot send.
  """

  # Brands are application configuration, and the mail is collected from the
  # shared Swoosh test process.
  use Tymeslot.DataCase, async: false

  @moduletag :workers

  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.BookingPages
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SendBookingPaymentRefunded
  alias TymeslotWeb.Endpoint

  setup do
    Application.put_env(:tymeslot, :email_service_module, EmailService)
    Application.put_env(:swoosh, :shared_test_process, self())

    on_exit(fn ->
      Application.put_env(:tymeslot, :email_service_module, Tymeslot.EmailServiceMock)
      Application.delete_env(:swoosh, :shared_test_process)
    end)

    user = insert(:user, email: "riley@host.test", name: "Riley Host")
    profile = insert(:profile, user: user, username: "riley", full_name: "Riley Host")
    page = insert(:booking_page, profile: profile, slug: "acme-page", name: "Acme page")
    type = insert(:meeting_type, user: user, name: "Intro call", duration_minutes: 30)
    :ok = BookingPages.set_meeting_type(page, type.id, true)

    acme = brand("acme", page.id)
    configure_brands([acme])

    %{user: user, page: page, acme: acme}
  end

  defp branded_meeting(ctx, attrs \\ []) do
    insert(
      :meeting,
      Keyword.merge(
        [
          organizer_user_id: ctx.user.id,
          organizer_name: "Riley Host",
          organizer_email: "riley@host.test",
          attendee_name: "Ada Booker",
          attendee_email: "ada@booker.test",
          booking_page_id: ctx.page.id,
          brand_key: "acme"
        ],
        attrs
      )
    )
  end

  defp sent_to(emails, address),
    do: Enum.find(emails, fn email -> Enum.any?(email.to, &(elem(&1, 1) == address)) end)

  defp collect_emails(acc \\ []) do
    receive do
      {:email, email} -> collect_emails([email | acc])
    after
      0 -> acc
    end
  end

  defp instance_sender do
    config = Application.get_env(:tymeslot, :email)
    {config[:from_name], config[:from_email]}
  end

  describe "a verified brand" do
    setup ctx do
      verify(ctx.acme)
      :ok
    end

    test "confirmations go out from the brand, with Reply-To and links kept", ctx do
      meeting = branded_meeting(ctx)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      emails = collect_emails()
      attendee = sent_to(emails, "ada@booker.test")
      host = sent_to(emails, "riley@host.test")

      assert attendee.from == {"Brand ACME Bookings", "bookings@acme.brand.test"}
      assert attendee.reply_to == {"Riley Host", "riley@host.test"}
      assert attendee.html_body =~ "https://acme.brand.test/riley/meeting/#{meeting.uid}/cancel"
      refute attendee.html_body =~ "#{Endpoint.url()}/riley/meeting/"

      assert host.from == {"Brand ACME Bookings", "bookings@acme.brand.test"}
      assert host.reply_to == {"Ada Booker", "ada@booker.test"}
    end

    test "reminders and cancellations go out from the brand too", ctx do
      meeting = branded_meeting(ctx)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_reminder_emails",
                 "meeting_id" => meeting.id,
                 "reminder_value" => 30,
                 "reminder_unit" => "minutes"
               })

      assert sent_to(collect_emails(), "ada@booker.test").from ==
               {"Brand ACME Bookings", "bookings@acme.brand.test"}

      meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_cancellation_emails",
                 "meeting_id" => meeting.id
               })

      cancellation = sent_to(collect_emails(), "ada@booker.test")
      assert cancellation.from == {"Brand ACME Bookings", "bookings@acme.brand.test"}
      # The way back to book again is the brand's page, on the brand's host.
      assert cancellation.html_body =~ "https://acme.brand.test/riley/acme-page"
    end

    test "the brand outlives a deleted page", ctx do
      meeting = branded_meeting(ctx)
      Repo.delete!(ctx.page)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      attendee = sent_to(collect_emails(), "ada@booker.test")
      assert attendee.from == {"Brand ACME Bookings", "bookings@acme.brand.test"}
      assert attendee.html_body =~ "https://acme.brand.test/riley/meeting/#{meeting.uid}/cancel"
    end

    test "a booking request's mail to the invitee shows the host over the brand's address",
         ctx do
      now = DateTime.utc_now(:second)

      meeting =
        branded_meeting(ctx,
          status: :awaiting_approval,
          approval_requested_at: now,
          approval_deadline_at: DateTime.add(now, 2, :day)
        )

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_booking_request_emails",
                 "meeting_id" => meeting.id
               })

      emails = collect_emails()
      assert sent_to(emails, "ada@booker.test").from == {"Riley Host", "bookings@acme.brand.test"}
      assert {_host_name, "bookings@acme.brand.test"} = sent_to(emails, "riley@host.test").from
    end

    test "unbranded bookings and account mail keep the instance sender", ctx do
      meeting = branded_meeting(ctx, brand_key: nil, booking_page_id: nil)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      attendee = sent_to(collect_emails(), "ada@booker.test")
      assert attendee.from == instance_sender()

      assert attendee.html_body =~
               "#{Endpoint.url()}/riley/meeting/#{meeting.uid}/cancel"

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_no_password_to_reset",
                 "user_id" => ctx.user.id
               })

      assert sent_to(collect_emails(), "riley@host.test").from == instance_sender()
    end

    test "a paid booking's refund notice goes out from the brand too", ctx do
      meeting = branded_meeting(ctx)
      payment = refunded_payment(meeting)

      assert :ok = perform_job(SendBookingPaymentRefunded, %{"booking_payment_id" => payment.id})

      assert sent_to(collect_emails(), "ada@booker.test").from ==
               {"Brand ACME Bookings", "bookings@acme.brand.test"}
    end
  end

  defp refunded_payment(meeting) do
    insert(:booking_payment,
      meeting_id: meeting.id,
      attendee_email: "ada@booker.test",
      attendee_name: "Ada Booker",
      refunded_amount_cents: 5000,
      status: :refunded,
      paid_at: DateTime.utc_now(:second)
    )
  end

  describe "a brand that cannot send" do
    test "holds a refund notice too", ctx do
      meeting = branded_meeting(ctx)
      payment = refunded_payment(meeting)

      assert {:snooze, _seconds} =
               perform_job(SendBookingPaymentRefunded, %{"booking_payment_id" => payment.id})

      assert collect_emails() == []
    end

    test "holds the booking's mail rather than send it from the instance", ctx do
      verify(ctx.acme, [:host])
      meeting = branded_meeting(ctx)

      assert {:snooze, seconds} =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      assert seconds >= 600
      assert collect_emails() == []
    end

    test "holds the mail of a key no brand has any more", ctx do
      verify(ctx.acme)
      configure_brands([])
      configure_brands([%{ctx.acme | key: "renamed"}])
      meeting = branded_meeting(ctx)

      assert {:snooze, _seconds} =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      assert collect_emails() == []
    end

    test "gives the mail up, recorded, after a week of holding", ctx do
      meeting = branded_meeting(ctx)

      assert {:discard,
              "Branded sender unavailable: the hostname of brand acme is not verified" <>
                _for_a_week} =
               perform_job(
                 EmailWorker,
                 %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id},
                 attempt: 1,
                 meta: %{"snoozed" => 1_008}
               )

      assert collect_emails() == []
    end
  end
end
