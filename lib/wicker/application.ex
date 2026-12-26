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
    # Las órdenes de entrega viven junto a los clientes, en el mismo directorio montado.
    entregas = if ruta_clientes, do: Wicker.Entregas

    topes = Application.get_env(:wicker, :topes, [])
    modelos = Application.get_env(:wicker, :modelos, [])
    esperas = Application.get_env(:wicker, :esperas_ms, [])
    relevos = Application.get_env(:wicker, :relevos, [])

    niveles =
      Map.new(Wicker.Turno.niveles(), fn n ->
        {n, %{tope: topes[n], modelos: modelos[n], espera_max: esperas[n], relevo: relevos[n]}}
      end)

    comun =
      [llave: llave, clientes: clientes, niveles: niveles] ++
        (Application.get_all_env(:wicker) |> Keyword.take([:llama_swap, :registro, :doll]))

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
          [llave: secreto, clientes: clientes, entregas: entregas, llave_llama: llave] ++
            Keyword.take(comun, [:llama_swap, :registro])

        [Supervisor.child_spec({Bandit, plug: {Wicker.Admin, opts}, port: puerto}, id: :admin)]
      else
        _ -> []
      end

    entrega = entrega(Application.get_env(:wicker, :entrega, []), entregas, niveles)
    telegram = telegram(Application.get_env(:wicker, :telegram, []), ruta_clientes)

    children =
      if(ruta_clientes,
        do: [
          {Wicker.Clientes, ruta: ruta_clientes},
          {Wicker.Entregas,
           ruta: Path.join(Path.dirname(ruta_clientes), "entregas.json"),
           clientes: Wicker.Clientes}
        ],
        else: []
      ) ++
        [
          {Wicker.Turno,
           gracia: Application.fetch_env!(:wicker, :gracia_ms),
           paciencia: Application.fetch_env!(:wicker, :paciencia_ms)},
          {Wicker.Cuota, registro: registro},
          {Finch, name: Wicker.Finch},
          {Task.Supervisor, name: Wicker.Tareas}
        ] ++ entradas ++ admin ++ entrega ++ telegram

    Supervisor.start_link(children, strategy: :one_for_one, name: Wicker.Supervisor)
  end

  # Las tres variables o ninguna: con una a medias, la página no sabría a quién creerle.
  defp entrega(cfg, entregas, niveles) do
    puerto = Application.get_env(:wicker, :entrega_puerto)
    valores = Keyword.take(cfg, [:equipo, :aud, :api])

    cond do
      Enum.all?(valores, fn {_, v} -> is_nil(v) end) or is_nil(puerto) ->
        []

      Enum.any?(valores, fn {_, v} -> is_nil(v) end) ->
        raise "WICKER_ENTREGA_EQUIPO, WICKER_ENTREGA_AUD y WICKER_ENTREGA_API van juntas o ninguna"

      is_nil(entregas) ->
        raise "la página de entrega necesita WICKER_CLIENTES"

      true ->
        opts = valores ++ [access: Wicker.Access, entregas: entregas, niveles: niveles]

        [
          {Wicker.Access, equipo: cfg[:equipo]},
          Supervisor.child_spec({Bandit, plug: {Wicker.Entrega, opts}, port: puerto},
            id: :entrega
          )
        ]
    end
  end

  # Sin token no hay adaptador. Con token, la llave y la lista de permitidos son obligatorias: una
  # lista vacía dejaría un bot que no contesta, y sin clientes la llave del bot no significaría nada.
  defp telegram(cfg, ruta_clientes) do
    cond do
      is_nil(cfg[:token]) ->
        []

      is_nil(cfg[:llave]) or cfg[:permitidos] in [nil, ""] or is_nil(ruta_clientes) ->
        raise "WICKER_TELEGRAM_TOKEN pide WICKER_TELEGRAM_LLAVE, WICKER_TELEGRAM_PERMITIDOS y WICKER_CLIENTES"

      true ->
        permitidos =
          cfg[:permitidos]
          |> String.split(",", trim: true)
          |> Enum.map(&String.to_integer(String.trim(&1)))

        [{Wicker.Telegram, Keyword.put(cfg, :permitidos, permitidos)}]
    end
  end
end
