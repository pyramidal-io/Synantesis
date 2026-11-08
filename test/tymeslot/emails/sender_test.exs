defmodule Tymeslot.Emails.SenderTest do
  use ExUnit.Case, async: true

  @moduletag :emails

  import Tymeslot.BrandTestHelpers, only: [brand: 2]

  alias Tymeslot.Emails.Branding
  alias Tymeslot.Emails.Sender
  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Infrastructure.Tasks

  setup do
    %{sender: Sender.for_brand(brand("acme", 1))}
  end

  test "the instance's sender unless one is bound" do
    assert Sender.current() == Sender.instance()
    assert Sender.current_brand() == nil
  end

  test "a bound sender is the From of the mail built under it, and only there", %{sender: sender} do
    email = Sender.with_sender(sender, fn -> MjmlEmail.base_email() end)
    assert email.from == {"Brand ACME Bookings", "bookings@acme.brand.test"}

    assert MjmlEmail.base_email().from == {Sender.instance().name, Sender.instance().email}
  end

  test "the brand is named in the mail's copy while bound", %{sender: sender} do
    assert Sender.with_sender(sender, &Branding.brand_name/0) == "Brand ACME"
  end

  test "a task started under a bound sender sends under it", %{sender: sender} do
    from_task =
      Sender.with_sender(sender, fn ->
        Task.await(Tasks.async(fn -> Sender.current().email end))
      end)

    assert from_task == "bookings@acme.brand.test"
  end

  test "the previous binding comes back, even after a raise", %{sender: sender} do
    assert_raise RuntimeError, fn ->
      Sender.with_sender(sender, fn -> raise "boom" end)
    end

    assert Sender.bound() == nil
  end
end
