defmodule Wicker.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    llave = Application.get_env(:wicker, :llave)

    clientes =
      with ruta when is_binary(ruta) <- Application.get_env(:wicker, :clientes),
           do: Wicker.Clientes.leer!(ruta)

    # Sin clientes, Wicker pondría su llave a cualquiera del tailnet; con clientes y sin llave,
    # las llaves propias de Wicker llegarían a llama-swap, que no las conoce.
    if is_nil(llave) != is_nil(clientes),
      do: raise("WICKER_CLIENTES y WICKER_LLAMA_SWAP_LLAVE van juntas o ninguna")

    topes = Application.get_env(:wicker, :topes, [])
    modelos = Application.get_env(:wicker, :modelos, [])
    esperas = Application.get_env(:wicker, :esperas_ms, [])

    niveles =
      Map.new(Wicker.Turno.niveles(), fn n ->
        {n, %{tope: topes[n], modelos: modelos[n], espera_max: esperas[n]}}
      end)

    comun =
      [llave: llave, clientes: clientes, niveles: niveles] ++
        (Application.get_all_env(:wicker) |> Keyword.take([:llama_swap, :registro]))

    entradas =
      for {nivel, puerto} <- Application.fetch_env!(:wicker, :entradas) do
        opts = [nivel: nivel] ++ comun

        Supervisor.child_spec(
          {Bandit, plug: {Wicker.Router, opts}, port: puerto},
          id: {:entrada, nivel}
        )
      end

    children =
      [
        {Wicker.Turno, gracia: Application.fetch_env!(:wicker, :gracia_ms)},
        Wicker.Cuota,
        {Finch, name: Wicker.Finch},
        {Task.Supervisor, name: Wicker.Tareas}
      ] ++ entradas

    Supervisor.start_link(children, strategy: :one_for_one, name: Wicker.Supervisor)
  end
end
