defmodule Tymeslot.Emails.Sender do
  @moduledoc """
  The identity mail is sent under: the instance's configured sender
  (`EMAIL_FROM_NAME`, `EMAIL_FROM_ADDRESS`), or a brand's verified one for
  the mail of a booking made under that brand (`Tymeslot.Brands`).

  The identity is process state for the length of one delivery, as the
  Gettext locale is: `with_sender/2` binds it around the work that builds
  and sends a booking's mail, and every template's `From`
  (`Tymeslot.Emails.Shared.MjmlEmail.base_email/1`, and the templates that
  show the organiser's name over the sending address) reads `current/0`.
  Tasks started through `Tymeslot.Infrastructure.Tasks` carry it, so the
  adapter task a send runs in and a handler's fan-out see the same one.
  Nothing binds it for account, operator or integration mail, which keep
  the instance sender.
  """

  alias Tymeslot.Brands.Brand

  @enforce_keys [:name, :email]
  defstruct [:name, :email, brand: nil]

  # The instance's name and address are required configuration
  # (`config/runtime.exs`), checked at boot by `Tymeslot.Mailer.HealthCheck`.
  @type t :: %__MODULE__{name: String.t(), email: String.t(), brand: Brand.t() | nil}

  @key {__MODULE__, :current}

  @doc "The instance's configured sender."
  @spec instance() :: t()
  def instance do
    config = Application.get_env(:tymeslot, :email, [])
    %__MODULE__{name: config[:from_name], email: config[:from_email]}
  end

  @doc "A brand's sender."
  @spec for_brand(Brand.t()) :: t()
  def for_brand(%Brand{} = brand),
    do: %__MODULE__{name: brand.from_name, email: brand.from_email, brand: brand}

  @doc "The sender bound for this delivery, else the instance's."
  @spec current() :: t()
  def current do
    case bound() do
      %__MODULE__{} = sender -> sender
      nil -> instance()
    end
  end

  @doc "The brand of the sender bound for this delivery, or nil."
  @spec current_brand() :: Brand.t() | nil
  def current_brand do
    case bound() do
      %__MODULE__{brand: brand} -> brand
      nil -> nil
    end
  end

  @doc """
  The sender bound in this process, or nil. `Tymeslot.Infrastructure.Tasks`
  captures it for the tasks it starts and restores it with `restore/1`.
  """
  @spec bound() :: t() | nil
  def bound do
    case Process.get(@key) do
      %__MODULE__{} = sender -> sender
      _none -> nil
    end
  end

  @doc "Binds `sender` (nil for none) in this process, as `bound/0` returned it."
  @spec restore(t() | nil) :: :ok
  def restore(nil) do
    Process.delete(@key)
    :ok
  end

  def restore(%__MODULE__{} = sender) do
    Process.put(@key, sender)
    :ok
  end

  @doc """
  Runs `fun` with `sender` bound, restoring whatever was bound before once it
  returns or raises. nil runs it under the instance sender.
  """
  @spec with_sender(t() | nil, (-> result)) :: result when result: var
  def with_sender(sender, fun) when is_function(fun, 0) do
    previous = bound()
    restore(sender)

    try do
      fun.()
    after
      restore(previous)
    end
  end
end
