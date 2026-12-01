defmodule Wicker.Cuota do
  @moduledoc """
  Cuotas por cliente (RF-06): peticiones por minuto y fichas de salida por día.

  El minuto es el del reloj (ventana fija) y el día es el de Guadalajara. Las fichas se suman
  cuando termina la respuesta, así que la última petición del día puede pasarse del límite por
  lo que permite el tope de su nivel.

  Los contadores viven en memoria; con `registro`, al arrancar se reconstruyen las fichas del día
  desde ahí (`Wicker.Uso`), así un reinicio no regala la cuota. Las peticiones del minuto no.
  Las fichas se suman a todo cliente, tenga o no cuota: si se le pone una a media jornada, ya
  trae lo que gastó.
  """
  use GenServer

  # México sin horario de verano desde 2022: la hora de Guadalajara es UTC-6 todo el año.
  @huso_s -6 * 3600

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, Keyword.get(opts, :registro),
      name: Keyword.get(opts, :name, __MODULE__)
    )
  end

  @doc "El segundo unix en que empezó el día de Guadalajara que contiene `ahora`."
  def inicio_dia(ahora), do: ahora - rem(ahora + @huso_s, 86_400)

  @doc """
  Cuenta una petición. `{:error, :dia | :minuto, segundos}` si ya no le toca, con los segundos
  que faltan para que vuelva a tocarle. Las peticiones rechazadas por minuto no cuentan.
  """
  def pasar(server, cliente, ahora \\ System.os_time(:second))
  def pasar(_server, %{por_minuto: nil, fichas_dia: nil}, _ahora), do: :ok
  def pasar(server, cliente, ahora), do: GenServer.call(server, {:pasar, cliente, ahora})

  @doc "Suma las fichas de salida de una respuesta al día del cliente."
  def sumar(server, cliente, fichas, ahora \\ System.os_time(:second)),
    do: GenServer.cast(server, {:sumar, cliente.nombre, fichas, ahora})

  @impl true
  def init(nil), do: {:ok, %{}}

  def init(registro) do
    ahora = System.os_time(:second)
    {dia, _} = dia(ahora)

    {:ok,
     Map.new(Wicker.Uso.fichas_hoy(registro, ahora), fn {nombre, fichas} ->
       {nombre, %{dia: dia, fichas: fichas, minuto: nil, n: 0}}
     end)}
  end

  @impl true
  def handle_call({:pasar, c, ahora}, _from, s) do
    {dia, falta_dia} = dia(ahora)
    minuto = div(ahora, 60)
    cuenta = al_dia(s[c.nombre], dia)
    n = if cuenta.minuto == minuto, do: cuenta.n, else: 0

    cond do
      c.fichas_dia && cuenta.fichas >= c.fichas_dia -> {:reply, {:error, :dia, falta_dia}, s}
      c.por_minuto && n >= c.por_minuto -> {:reply, {:error, :minuto, 60 - rem(ahora, 60)}, s}
      true -> {:reply, :ok, Map.put(s, c.nombre, %{cuenta | minuto: minuto, n: n + 1})}
    end
  end

  @impl true
  def handle_cast({:sumar, nombre, fichas, ahora}, s) do
    {dia, _} = dia(ahora)
    cuenta = al_dia(s[nombre], dia)
    {:noreply, Map.put(s, nombre, %{cuenta | fichas: cuenta.fichas + fichas})}
  end

  defp al_dia(%{dia: dia} = cuenta, dia), do: cuenta
  defp al_dia(_, dia), do: %{dia: dia, fichas: 0, minuto: nil, n: 0}

  defp dia(ahora) do
    local = ahora + @huso_s
    {div(local, 86_400), 86_400 - rem(local, 86_400)}
  end
end
