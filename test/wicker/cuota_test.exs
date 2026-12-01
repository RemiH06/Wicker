defmodule Wicker.CuotaTest do
  use ExUnit.Case, async: true

  alias Wicker.Cuota

  setup context, do: {:ok, cuota: start_supervised!({Cuota, name: context.test})}

  defp cliente(limites), do: Map.merge(%{nombre: "c", por_minuto: nil, fichas_dia: nil}, limites)

  # 2026-12-01 00:00:00 en Guadalajara (06:00 UTC).
  @medianoche 1_796_104_800

  test "por minuto: ventana fija del reloj y Retry-After hasta el siguiente minuto", %{cuota: q} do
    c = cliente(%{por_minuto: 2})
    t = @medianoche + 45

    assert Cuota.pasar(q, c, t) == :ok
    assert Cuota.pasar(q, c, t + 1) == :ok
    assert Cuota.pasar(q, c, t + 2) == {:error, :minuto, 13}
    # El rechazo no cuenta y el minuto siguiente empieza de cero.
    assert Cuota.pasar(q, c, t + 15) == :ok
    assert Cuota.pasar(q, c, t + 16) == :ok
    assert Cuota.pasar(q, c, t + 17) == {:error, :minuto, 58}
  end

  test "por día: cuenta fichas hasta la medianoche de Guadalajara", %{cuota: q} do
    c = cliente(%{fichas_dia: 100})
    tarde = @medianoche - 3600

    assert Cuota.pasar(q, c, tarde) == :ok
    Cuota.sumar(q, c, 60, tarde)
    assert Cuota.pasar(q, c, tarde) == :ok
    Cuota.sumar(q, c, 60, tarde)
    assert Cuota.pasar(q, c, tarde) == {:error, :dia, 3600}
    assert Cuota.pasar(q, c, @medianoche) == :ok
  end

  test "los clientes no comparten cuenta y sin límites siempre pasa", %{cuota: q} do
    a = cliente(%{nombre: "a", por_minuto: 1})
    b = cliente(%{nombre: "b", por_minuto: 1})

    assert Cuota.pasar(q, a, @medianoche) == :ok
    assert Cuota.pasar(q, b, @medianoche) == :ok
    assert {:error, :minuto, _} = Cuota.pasar(q, a, @medianoche)
    assert Enum.all?(1..5, fn _ -> Cuota.pasar(q, cliente(%{}), @medianoche) == :ok end)
  end

  defp registro(lineas) do
    ruta = Wicker.Prueba.temporal(".jsonl")
    File.write!(ruta, ["no es json\n" | Enum.map(lineas, &[JSON.encode!(&1), ?\n])])
    ruta
  end

  defp ts(unix), do: unix |> DateTime.from_unix!() |> DateTime.to_iso8601()

  test "el uso sale del registro: hoy de Guadalajara y 7 días, rechazos aparte" do
    ahora = @medianoche + 3600

    ruta =
      registro([
        %{cliente: "a", ts: ts(@medianoche - 8 * 86_400), fichas_salida: 1000},
        %{cliente: "a", ts: ts(@medianoche - 3600), fichas_entrada: 7, fichas_salida: 5},
        %{ts: ts(@medianoche + 60), fichas_salida: 99},
        %{cliente: "a", ts: ts(@medianoche + 60), fichas_entrada: 3, fichas_salida: 10},
        %{cliente: "a", ts: ts(@medianoche + 120), rechazo: "cuota_minuto", estado: 429},
        %{cliente: "b", ts: ts(@medianoche + 180), estado: "error", fichas_salida: nil}
      ])

    uso = Wicker.Uso.resumen(ruta, ahora)

    assert uso["a"].hoy == %{
             peticiones: 1,
             rechazos: %{"cuota_minuto" => 1},
             fichas_entrada: 3,
             fichas_salida: 10,
             ultima: ts(@medianoche + 120)
           }

    assert %{peticiones: 2, fichas_entrada: 10, fichas_salida: 15} = uso["a"].semana
    assert %{peticiones: 1, fichas_salida: 0} = uso["b"].hoy
    assert Map.keys(uso) == ["a", "b"]
    assert Wicker.Uso.fichas_hoy(ruta, ahora) == %{"a" => 10, "b" => 0}
  end

  test "al arrancar, las fichas del día salen del registro: un reinicio no regala cuota" do
    ahora = System.os_time(:second)
    ruta = registro([%{cliente: "c", ts: ts(ahora), fichas_salida: 120}])
    q = start_supervised!({Cuota, name: :"cuota reconstruida", registro: ruta}, id: :reconstruida)

    assert {:error, :dia, _} = Cuota.pasar(q, cliente(%{fichas_dia: 100}), ahora)
    assert Cuota.pasar(q, cliente(%{nombre: "otro", fichas_dia: 100}), ahora) == :ok
  end
end
