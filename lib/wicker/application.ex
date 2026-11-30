defmodule Wicker.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    comun = Application.get_all_env(:wicker) |> Keyword.take([:llama_swap, :llave, :registro])

    entradas =
      for {nivel, puerto} <- Application.fetch_env!(:wicker, :entradas) do
        Supervisor.child_spec(
          {Bandit, plug: {Wicker.Router, [nivel: nivel] ++ comun}, port: puerto},
          id: {:entrada, nivel}
        )
      end

    children =
      [
        Wicker.Turno,
        {Finch, name: Wicker.Finch},
        {Task.Supervisor, name: Wicker.Tareas}
      ] ++ entradas

    Supervisor.start_link(children, strategy: :one_for_one, name: Wicker.Supervisor)
  end
end
