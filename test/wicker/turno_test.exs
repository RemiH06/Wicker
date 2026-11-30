defmodule Wicker.TurnoTest do
  use ExUnit.Case, async: true

  alias Wicker.Turno

  setup context do
    {:ok, t: start_supervised!({Turno, name: context.test})}
  end

  # Un cliente que pide el turno, avisa cuando entra y lo suelta cuando se le dice.
  defp cliente(t, nivel, etiqueta) do
    yo = self()

    spawn(fn ->
      :ok = Turno.pedir(t, nivel)
      send(yo, {:entra, etiqueta})

      receive do
        :suelta -> :ok = Turno.soltar(t)
      end
    end)
  end

  # Espera a que haya `n` peticiones formadas, para fijar el orden de llegada.
  defp espera_fila(t, n, intentos \\ 100) do
    formadas = :sys.get_state(t).filas |> Map.values() |> Enum.map(&:queue.len/1) |> Enum.sum()

    cond do
      formadas == n -> :ok
      intentos == 0 -> flunk("esperaba #{n} en fila, hay #{formadas}")
      true -> Process.sleep(5) && espera_fila(t, n, intentos - 1)
    end
  end

  test "con el turno libre, entra al momento", %{t: t} do
    assert Turno.pedir(t, :bajo) == :ok
  end

  test "RF-03: al soltar un bajo, entra el alto aunque el otro bajo llegó antes", %{t: t} do
    corriendo = cliente(t, :bajo, :bajo1)
    assert_receive {:entra, :bajo1}

    bajo2 = cliente(t, :bajo, :bajo2)
    espera_fila(t, 1)
    alto = cliente(t, :alto, :alto)
    espera_fila(t, 2)

    send(corriendo, :suelta)
    assert_receive {:entra, :alto}
    refute_received {:entra, :bajo2}

    send(alto, :suelta)
    assert_receive {:entra, :bajo2}
    send(bajo2, :suelta)
  end

  test "dentro del mismo nivel entra el más viejo", %{t: t} do
    corriendo = cliente(t, :alto, :primero)
    assert_receive {:entra, :primero}

    a = cliente(t, :medio, :a)
    espera_fila(t, 1)
    b = cliente(t, :medio, :b)
    espera_fila(t, 2)

    send(corriendo, :suelta)
    assert_receive {:entra, :a}
    send(a, :suelta)
    assert_receive {:entra, :b}
    send(b, :suelta)
  end

  test "lo que ya corre no se interrumpe por un alto", %{t: t} do
    corriendo = cliente(t, :bajo, :bajo)
    assert_receive {:entra, :bajo}

    alto = cliente(t, :alto, :alto)
    espera_fila(t, 1)
    refute_receive {:entra, :alto}, 50

    send(corriendo, :suelta)
    assert_receive {:entra, :alto}
    send(alto, :suelta)
  end

  test "si muere quien tiene el turno, entra el siguiente", %{t: t} do
    corriendo = cliente(t, :alto, :muere)
    assert_receive {:entra, :muere}

    siguiente = cliente(t, :bajo, :siguiente)
    espera_fila(t, 1)

    Process.exit(corriendo, :kill)
    assert_receive {:entra, :siguiente}
    send(siguiente, :suelta)
  end

  test "si muere alguien en espera, sale de la fila", %{t: t} do
    corriendo = cliente(t, :alto, :corriendo)
    assert_receive {:entra, :corriendo}

    rendido = cliente(t, :alto, :rendido)
    espera_fila(t, 1)
    Process.exit(rendido, :kill)
    espera_fila(t, 0)

    send(corriendo, :suelta)
    refute_receive {:entra, :rendido}, 50
    assert Turno.pedir(t, :bajo) == :ok
  end

  test "soltar sin tener el turno es un error", %{t: t} do
    assert Turno.soltar(t) == {:error, :sin_turno}
  end

  test "pedir dos veces el mismo turno es un error, no un bloqueo", %{t: t} do
    assert Turno.pedir(t, :alto) == :ok
    assert Turno.pedir(t, :alto) == {:error, :ya_tienes_turno}
  end
end
