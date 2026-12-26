defmodule Wicker.TurnoTest do
  use ExUnit.Case, async: true

  import Wicker.Prueba
  alias Wicker.Turno

  # Sin gracia y con una paciencia que no se acaba, salvo `@tag gracia: ms` o `@tag paciencia: ms`.
  setup context do
    opts = [
      name: context.test,
      gracia: context[:gracia] || 0,
      paciencia: context[:paciencia] || 60_000
    ]

    {:ok, t: start_supervised!({Turno, opts})}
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

  test "con el turno libre, entra al momento", %{t: t} do
    assert Turno.pedir(t, :bajo) == :ok
  end

  test "el estado dice quién tiene el turno y quién espera, en orden", %{t: t} do
    assert Turno.estado(t) == %{
             actual: nil,
             reservado: nil,
             filas: %{alto: [], medio: [], bajo: []}
           }

    :ok = Turno.pedir(t, :alto, :infinity, "remi")

    for {quien, n} <- [{"b1", 1}, {"b2", 2}] do
      spawn(fn -> Turno.pedir(t, :bajo, :infinity, quien) end)
      espera_fila(t, n)
    end

    assert Turno.estado(t) == %{
             actual: %{nivel: :alto, quien: "remi"},
             reservado: nil,
             filas: %{alto: [], medio: [], bajo: ["b1", "b2"]}
           }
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

  @tag gracia: 100
  test "gracia: un alto que vuelve dentro de la ventana entra antes que el bajo en espera",
       %{t: t} do
    alto1 = cliente(t, :alto, :alto1)
    assert_receive {:entra, :alto1}
    bajo = cliente(t, :bajo, :bajo)
    espera_fila(t, 1)

    send(alto1, :suelta)
    refute_receive {:entra, :bajo}, 30
    alto2 = cliente(t, :alto, :alto2)
    assert_receive {:entra, :alto2}

    send(alto2, :suelta)
    assert_receive {:entra, :bajo}, 500
    send(bajo, :suelta)
  end

  @tag gracia: 100
  test "gracia: si el alto no vuelve, el bajo entra al cerrarse la ventana", %{t: t} do
    alto = cliente(t, :alto, :alto)
    assert_receive {:entra, :alto}
    bajo = cliente(t, :bajo, :bajo)
    espera_fila(t, 1)

    send(alto, :suelta)
    refute_receive {:entra, :bajo}, 60
    assert_receive {:entra, :bajo}, 500
    send(bajo, :suelta)
  end

  @tag gracia: 100
  test "gracia: un bajo que llega con el turno libre dentro de la ventana también espera",
       %{t: t} do
    :ok = Turno.pedir(t, :alto)
    :ok = Turno.soltar(t)

    bajo = cliente(t, :bajo, :bajo)
    refute_receive {:entra, :bajo}, 60
    assert_receive {:entra, :bajo}, 500
    send(bajo, :suelta)
  end

  @tag gracia: 100
  test "gracia: un medio no entra en la ventana de un alto", %{t: t} do
    :ok = Turno.pedir(t, :alto)
    :ok = Turno.soltar(t)

    medio = cliente(t, :medio, :medio)
    refute_receive {:entra, :medio}, 60
    assert_receive {:entra, :medio}, 500
    send(medio, :suelta)
  end

  @tag gracia: 1000
  test "gracia: al soltar el nivel más bajo no hay ventana", %{t: t} do
    bajo1 = cliente(t, :bajo, :bajo1)
    assert_receive {:entra, :bajo1}
    bajo2 = cliente(t, :bajo, :bajo2)
    espera_fila(t, 1)

    send(bajo1, :suelta)
    assert_receive {:entra, :bajo2}, 100
    send(bajo2, :suelta)
  end

  @tag gracia: 100
  test "gracia: también se abre si muere el alto que tenía el turno", %{t: t} do
    alto = cliente(t, :alto, :alto)
    assert_receive {:entra, :alto}
    bajo = cliente(t, :bajo, :bajo)
    espera_fila(t, 1)

    Process.exit(alto, :kill)
    refute_receive {:entra, :bajo}, 60
    assert_receive {:entra, :bajo}, 500
    send(bajo, :suelta)
  end

  @tag gracia: 50
  test "gracia: el aviso de una ventana vieja no adelanta a nadie", %{t: t} do
    # Primera ventana: la cierra un alto que vuelve. Su aviso llega mientras ese alto corre
    # y no debe soltarle el turno a nadie.
    :ok = Turno.pedir(t, :alto)
    :ok = Turno.soltar(t)
    otro = cliente(t, :alto, :otro)
    assert_receive {:entra, :otro}
    bajo = cliente(t, :bajo, :bajo)
    espera_fila(t, 1)

    refute_receive {:entra, :bajo}, 120
    send(otro, :suelta)
    assert_receive {:entra, :bajo}, 500
    send(bajo, :suelta)
  end

  @tag gracia: 100, paciencia: 40
  test "paciencia: una tanda de medio cede a un bajo que ya esperó, uno por turno", %{t: t} do
    medio1 = cliente(t, :medio, :medio1)
    assert_receive {:entra, :medio1}
    bajo1 = cliente(t, :bajo, :bajo1)
    espera_fila(t, 1)
    bajo2 = cliente(t, :bajo, :bajo2)
    espera_fila(t, 2)
    medio2 = cliente(t, :medio, :medio2)
    espera_fila(t, 3)
    Process.sleep(60)

    # Entra el bajo más viejo, sin esperar la ventana de gracia.
    send(medio1, :suelta)
    assert_receive {:entra, :bajo1}, 50
    # Tras un bajo le toca al medio, aunque el otro bajo también haya esperado.
    send(bajo1, :suelta)
    assert_receive {:entra, :medio2}, 50
    send(medio2, :suelta)
    assert_receive {:entra, :bajo2}, 50
    send(bajo2, :suelta)
  end

  @tag gracia: 100, paciencia: 40
  test "paciencia: también si la tanda muere, pero nunca antes que un alto", %{t: t} do
    medio = cliente(t, :medio, :medio)
    assert_receive {:entra, :medio}
    bajo = cliente(t, :bajo, :bajo)
    espera_fila(t, 1)
    alto = cliente(t, :alto, :alto)
    espera_fila(t, 2)
    otro = cliente(t, :medio, :otro)
    espera_fila(t, 3)
    Process.sleep(60)

    send(medio, :suelta)
    assert_receive {:entra, :alto}
    # Al soltar un alto sigue la prioridad de siempre: el medio va antes que el bajo.
    send(alto, :suelta)
    assert_receive {:entra, :otro}, 500
    Process.exit(otro, :kill)
    assert_receive {:entra, :bajo}, 50
    send(bajo, :suelta)
  end

  @tag gracia: 100
  test "paciencia: un bajo recién llegado no adelanta a un medio", %{t: t} do
    medio1 = cliente(t, :medio, :medio1)
    assert_receive {:entra, :medio1}
    bajo = cliente(t, :bajo, :bajo)
    espera_fila(t, 1)

    send(medio1, :suelta)
    refute_receive {:entra, :bajo}, 40
    medio2 = cliente(t, :medio, :medio2)
    assert_receive {:entra, :medio2}, 50
    send(medio2, :suelta)
    assert_receive {:entra, :bajo}, 500
    send(bajo, :suelta)
  end

  @tag gracia: 100, paciencia: 0
  test "paciencia: una tanda de alto no cede", %{t: t} do
    alto1 = cliente(t, :alto, :alto1)
    assert_receive {:entra, :alto1}
    bajo = cliente(t, :bajo, :bajo)
    espera_fila(t, 1)

    send(alto1, :suelta)
    refute_receive {:entra, :bajo}, 40
    alto2 = cliente(t, :alto, :alto2)
    assert_receive {:entra, :alto2}, 50
    send(alto2, :suelta)
    assert_receive {:entra, :bajo}, 500
    send(bajo, :suelta)
  end

  test "RF-04: quien espera de más sale de la fila con error y no se lleva el turno", %{t: t} do
    :ok = Turno.pedir(t, :alto)
    yo = self()
    spawn(fn -> send(yo, {:bajo, Turno.pedir(t, :bajo, 50)}) end)

    assert_receive {:bajo, {:error, :espera}}, 500
    espera_fila(t, 0)
    :ok = Turno.soltar(t)
    # Si el bajo se hubiera quedado con el turno, esto se bloquearía.
    assert Turno.pedir(t, :alto, 100) == :ok
  end

  test "RF-04: si entra antes de vencer, el vencimiento no lo saca", %{t: t} do
    alto = cliente(t, :alto, :alto)
    assert_receive {:entra, :alto}
    yo = self()

    spawn(fn ->
      send(yo, {:bajo, Turno.pedir(t, :bajo, 100)})
      Process.sleep(200)
      send(yo, {:sigue, :sys.get_state(t).actual |> elem(0) == self()})
    end)

    espera_fila(t, 1)
    send(alto, :suelta)
    assert_receive {:bajo, :ok}, 500
    assert_receive {:sigue, true}, 500
  end

  test "soltar sin tener el turno es un error", %{t: t} do
    assert Turno.soltar(t) == {:error, :sin_turno}
  end

  test "pedir dos veces el mismo turno es un error, no un bloqueo", %{t: t} do
    assert Turno.pedir(t, :alto) == :ok
    assert Turno.pedir(t, :alto) == {:error, :ya_tienes_turno}
  end
end
