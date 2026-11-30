defmodule Wicker.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      Wicker.Turno
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Wicker.Supervisor)
  end
end
