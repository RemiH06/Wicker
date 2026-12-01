defmodule Wicker.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    llave = Application.get_env(:wicker, :llave)
    ruta_clientes = Application.get_env(:wicker, :clientes)
    registro = Application.fetch_env!(:wicker, :registro)

    # Sin clientes, Wicker pondría su llave a cualquiera del tailnet; con clientes y sin llave,
    # las llaves propias de Wicker llegarían a llama-swap, que no las conoce.
    if is_nil(llave) != is_nil(ruta_clientes),
      do: raise("WICKER_CLIENTES y WICKER_LLAMA_SWAP_LLAVE van juntas o ninguna")

    clientes = if ruta_clientes, do: Wicker.Clientes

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

    # Sin llave de administración no hay puerto de administración.
    admin =
      with puerto when is_integer(puerto) <- Application.get_env(:wicker, :admin_puerto),
           secreto when is_binary(secreto) <- Application.get_env(:wicker, :admin_llave) do
        opts =
          [llave: secreto, clientes: clientes, llave_llama: llave] ++
            Keyword.take(comun, [:llama_swap, :registro])

        [Supervisor.child_spec({Bandit, plug: {Wicker.Admin, opts}, port: puerto}, id: :admin)]
      else
        _ -> []
      end

    children =
      if(ruta_clientes, do: [{Wicker.Clientes, ruta: ruta_clientes}], else: []) ++
        [
          {Wicker.Turno, gracia: Application.fetch_env!(:wicker, :gracia_ms)},
          {Wicker.Cuota, registro: registro},
          {Finch, name: Wicker.Finch},
          {Task.Supervisor, name: Wicker.Tareas}
        ] ++ entradas ++ admin

    Supervisor.start_link(children, strategy: :one_for_one, name: Wicker.Supervisor)
  end
end
