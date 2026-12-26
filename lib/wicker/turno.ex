defmodule Wicker.Turno do
  @moduledoc """
  Un turno a la vez hacia llama-swap (corre con `-np 1`).

  Al liberarse el turno entra la petición en espera del nivel más alto y,
  dentro del mismo nivel, la más vieja. Lo que ya corre no se interrumpe.

  Ventana de gracia: cuando suelta el turno un nivel que no es el más bajo y no
  hay nadie de su nivel o más arriba esperando, el turno queda guardado
  `gracia` ms para ese nivel o uno más alto. Un cliente de varios turnos (un
  Baker, una cola de `analizar`) tarda milisegundos entre una respuesta y la
  siguiente petición; sin la gracia, en ese hueco entra un bajo y le hace
  esperar una respuesta entera. Es la idea del planificador anticipatorio de
  discos. Costo: hasta `gracia` ms de GPU quieta cuando el alto no vuelve.

  Paciencia: un nivel medio que pide sin pausas (un trabajo por lotes) no deja fuera a los bajos.
  Cuando un medio suelta el turno y el bajo más viejo ya esperó `paciencia` ms, entra ese bajo, sin
  ventana de gracia y aunque haya más medios formados. Al soltarlo sigue la prioridad de siempre, así
  que entra a lo más un bajo por cada turno medio. Un alto que espera va antes, y una serie de altos
  no cede: es el nivel de quien está frente a la pantalla.

  Quien tiene el turno lo suelta cuando llama-swap terminó de responder, no
  cuando el cliente se desconecta: cancelar del lado del cliente no libera al
  servidor. Si el proceso que lo tiene muere, el turno se libera solo.

  Espera acotada (RF-04): quien pide con `espera` en ms sale de la fila con
  `{:error, :espera}` si en ese tiempo no le tocó. El vencimiento lo lleva este
  proceso y no un timeout de `GenServer.call`: así no hay carrera entre vencer y
  recibir el turno (o sale de la fila, o ya lo tiene).
  """
  use GenServer

  @niveles [:alto, :medio, :bajo]
  @gracia 300
  # Con turnos medios de ~53 s, el primer bajo de la fila espera ~73 s en el peor caso: cabe en los
  # 80 s de `espera_max` de producción.
  @paciencia 20_000

  def start_link(opts \\ []) do
    {nombre, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: nombre)
  end

  @doc "Los niveles, del más alto al más bajo."
  def niveles, do: @niveles

  @doc """
  Bloquea hasta que el proceso que llama tiene el turno, o hasta `espera` ms.
  `quien` es solo una etiqueta (el nombre del cliente) para `estado/1`.
  """
  def pedir(server \\ __MODULE__, nivel, espera \\ :infinity, quien \\ nil)
      when nivel in @niveles and (espera == :infinity or (is_integer(espera) and espera >= 0)) do
    GenServer.call(server, {:pedir, nivel, espera, quien}, :infinity)
  end

  @doc "Quién tiene el turno, para qué nivel está guardado y quién espera en cada fila, en orden."
  def estado(server \\ __MODULE__), do: GenServer.call(server, :estado)

  @doc "Suelta el turno; solo lo puede soltar quien lo tiene."
  def soltar(server \\ __MODULE__) do
    GenServer.call(server, :soltar)
  end

  @impl true
  def init(opts) do
    gracia = Keyword.get(opts, :gracia, @gracia)
    paciencia = Keyword.get(opts, :paciencia, @paciencia)
    true = is_integer(gracia) and gracia >= 0 and is_integer(paciencia) and paciencia >= 0

    # actual: nil o {pid, mref, nivel, quien}. reservado: nil o {nivel, ficha} mientras corre la gracia.
    # En las filas, cada quien es {from, mref, quien, desde}.
    {:ok,
     %{
       actual: nil,
       reservado: nil,
       gracia: gracia,
       paciencia: paciencia,
       filas: Map.new(@niveles, &{&1, :queue.new()})
     }}
  end

  @impl true
  def handle_call({:pedir, _nivel, _espera, _quien}, {pid, _}, %{actual: {pid, _, _, _}} = s) do
    # Pedirlo dos veces dejaría al proceso esperándose a sí mismo para siempre.
    {:reply, {:error, :ya_tienes_turno}, s}
  end

  def handle_call({:pedir, nivel, espera, quien}, {pid, _} = from, %{actual: nil} = s) do
    if alcanza?(nivel, s.reservado) do
      {:reply, :ok, %{s | actual: {pid, Process.monitor(pid), nivel, quien}, reservado: nil}}
    else
      formar(s, nivel, espera, quien, from)
    end
  end

  def handle_call({:pedir, nivel, espera, quien}, from, s),
    do: formar(s, nivel, espera, quien, from)

  def handle_call(:estado, _from, s) do
    actual = with {_, _, nivel, quien} <- s.actual, do: %{nivel: nivel, quien: quien}
    reservado = with {nivel, _} <- s.reservado, do: nivel

    filas =
      Map.new(s.filas, fn {n, q} -> {n, for({_, _, quien, _} <- :queue.to_list(q), do: quien)} end)

    {:reply, %{actual: actual, reservado: reservado, filas: filas}, s}
  end

  def handle_call(:soltar, {pid, _}, %{actual: {pid, mref, nivel, _}} = s) do
    Process.demonitor(mref, [:flush])
    {:reply, :ok, liberar(s, nivel)}
  end

  def handle_call(:soltar, _from, s), do: {:reply, {:error, :sin_turno}, s}

  @impl true
  def handle_info({:DOWN, mref, :process, _pid, _}, %{actual: {_, mref, nivel, _}} = s) do
    {:noreply, liberar(s, nivel)}
  end

  # Murió alguien que esperaba (el cliente se rindió): sale de su fila.
  def handle_info({:DOWN, mref, :process, _pid, _}, s) do
    {_, s} = sacar(s, mref)
    {:noreply, s}
  end

  # Si ya no está en ninguna fila es que entró antes de vencer: no pasa nada.
  def handle_info({:vencio, mref}, s) do
    case sacar(s, mref) do
      {nil, s} ->
        {:noreply, s}

      {from, s} ->
        Process.demonitor(mref, [:flush])
        GenServer.reply(from, {:error, :espera})
        {:noreply, s}
    end
  end

  # La ficha distingue esta gracia de una vieja cuyo aviso llegó tarde.
  def handle_info({:fin_gracia, ficha}, %{reservado: {_, ficha}} = s) do
    {:noreply, siguiente(%{s | reservado: nil})}
  end

  def handle_info({:fin_gracia, _vieja}, s), do: {:noreply, s}

  defp formar(s, nivel, espera, quien, {pid, _} = from) do
    mref = Process.monitor(pid)
    if espera != :infinity, do: Process.send_after(self(), {:vencio, mref}, espera)
    {:noreply, update_in(s.filas[nivel], &:queue.in({from, mref, quien, ahora()}, &1))}
  end

  # Saca de su fila a quien espera con `mref`; devuelve su `from`, o nil si no estaba.
  defp sacar(s, mref) do
    Enum.reduce(s.filas, {nil, s}, fn {nivel, q}, {encontrado, s} ->
      case Enum.find(:queue.to_list(q), fn {_, r, _, _} -> r == mref end) do
        nil ->
          {encontrado, s}

        {from, _, _, _} ->
          {from, put_in(s.filas[nivel], :queue.filter(fn {_, r, _, _} -> r != mref end, q))}
      end
    end)
  end

  defp liberar(s, nivel) do
    s = %{s | actual: nil}

    espera = primero(s)

    cond do
      nivel == :medio and espera != :alto and impaciente?(s) -> entra(s, :bajo)
      not gracia?(s, nivel) -> siguiente(s)
      espera != nil and alcanza?(espera, {nivel, nil}) -> siguiente(s)
      true -> reservar(s, nivel)
    end
  end

  # ¿El bajo más viejo ya esperó lo suyo?
  defp impaciente?(s) do
    case :queue.peek(s.filas.bajo) do
      {:value, {_, _, _, desde}} -> ahora() - desde >= s.paciencia
      :empty -> false
    end
  end

  defp gracia?(s, nivel), do: s.gracia > 0 and nivel != List.last(@niveles)

  defp reservar(s, nivel) do
    ficha = make_ref()
    Process.send_after(self(), {:fin_gracia, ficha}, s.gracia)
    %{s | reservado: {nivel, ficha}}
  end

  # Sin reserva entra cualquiera; con reserva, su nivel o uno más alto.
  defp alcanza?(_nivel, nil), do: true
  defp alcanza?(nivel, {reservado, _}), do: rango(nivel) <= rango(reservado)

  defp rango(nivel), do: Enum.find_index(@niveles, &(&1 == nivel))

  # El nivel más alto con alguien esperando, o nil.
  defp primero(s), do: Enum.find(@niveles, &(not :queue.is_empty(s.filas[&1])))

  defp siguiente(s) do
    case primero(s) do
      nil -> s
      nivel -> entra(s, nivel)
    end
  end

  # Le da el turno al más viejo de la fila de `nivel`.
  defp entra(s, nivel) do
    {{:value, {{pid, _} = from, mref, quien, _}}, resto} = :queue.out(s.filas[nivel])
    GenServer.reply(from, :ok)
    %{s | actual: {pid, mref, nivel, quien}, filas: %{s.filas | nivel => resto}}
  end

  defp ahora, do: System.monotonic_time(:millisecond)
end
