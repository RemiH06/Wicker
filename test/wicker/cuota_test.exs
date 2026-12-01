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
end
