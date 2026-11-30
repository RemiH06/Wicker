defmodule Wicker.Turno do
  @moduledoc """
  Un turno a la vez hacia llama-swap (corre con `-np 1`).

  Al liberarse el turno entra la petición en espera del nivel más alto y,
  dentro del mismo nivel, la más vieja. Lo que ya corre no se interrumpe.

  Quien tiene el turno lo suelta cuando llama-swap terminó de responder, no
  cuando el cliente se desconecta: cancelar del lado del cliente no libera al
  servidor. Si el proceso que lo tiene muere, el turno se libera solo.
  """
  use GenServer

  @niveles [:alto, :medio, :bajo]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Bloquea hasta que el proceso que llama tiene el turno."
  def pedir(server \\ __MODULE__, nivel) when nivel in @niveles do
    GenServer.call(server, {:pedir, nivel}, :infinity)
  end

  @doc "Suelta el turno; solo lo puede soltar quien lo tiene."
  def soltar(server \\ __MODULE__) do
    GenServer.call(server, :soltar)
  end

  @impl true
  def init(:ok) do
    {:ok, %{actual: nil, filas: Map.new(@niveles, &{&1, :queue.new()})}}
  end

  @impl true
  def handle_call({:pedir, _nivel}, {pid, _}, %{actual: {pid, _}} = s) do
    # Pedirlo dos veces dejaría al proceso esperándose a sí mismo para siempre.
    {:reply, {:error, :ya_tienes_turno}, s}
  end

  def handle_call({:pedir, _nivel}, {pid, _}, %{actual: nil} = s) do
    {:reply, :ok, %{s | actual: {pid, Process.monitor(pid)}}}
  end

  def handle_call({:pedir, nivel}, {pid, _} = from, s) do
    mref = Process.monitor(pid)
    {:noreply, update_in(s.filas[nivel], &:queue.in({from, mref}, &1))}
  end

  def handle_call(:soltar, {pid, _}, %{actual: {pid, mref}} = s) do
    Process.demonitor(mref, [:flush])
    {:reply, :ok, siguiente(%{s | actual: nil})}
  end

  def handle_call(:soltar, _from, s), do: {:reply, {:error, :sin_turno}, s}

  @impl true
  def handle_info({:DOWN, mref, :process, _pid, _}, %{actual: {_, mref}} = s) do
    {:noreply, siguiente(%{s | actual: nil})}
  end

  # Murió alguien que esperaba (el cliente se rindió): sale de su fila.
  def handle_info({:DOWN, mref, :process, _pid, _}, s) do
    filas = Map.new(s.filas, fn {n, q} -> {n, :queue.filter(fn {_, r} -> r != mref end, q)} end)
    {:noreply, %{s | filas: filas}}
  end

  defp siguiente(s) do
    case Enum.find(@niveles, &(not :queue.is_empty(s.filas[&1]))) do
      nil ->
        s

      nivel ->
        {{:value, {{pid, _} = from, mref}}, resto} = :queue.out(s.filas[nivel])
        GenServer.reply(from, :ok)
        %{s | actual: {pid, mref}, filas: %{s.filas | nivel => resto}}
    end
  end
end
