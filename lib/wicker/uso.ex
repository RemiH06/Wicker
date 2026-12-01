defmodule Wicker.Uso do
  @moduledoc """
  Uso por cliente sacado del registro (RF-07): lo de hoy (día de Guadalajara, como las cuotas) y
  lo de los últimos 7 días contando hoy. Lo lee la administración y, al arrancar, `Wicker.Cuota`
  para no empezar el día en cero.

  Una línea con `rechazo` cuenta como rechazo por su motivo; las demás, como petición atendida
  (aunque llama-swap haya respondido un error). Líneas sin `cliente` (de antes de las llaves) o
  ilegibles se saltan.

  shortcut: lee el registro completo en cada consulta (con `-np 1` crece unos cientos de KB por
  semana); rotarlo o leer desde el final si pasa de decenas de MB.
  """

  @dia 86_400

  @doc "Mapa de nombre de cliente a `%{hoy: agregado, semana: agregado}`."
  def resumen(ruta, ahora \\ System.os_time(:second)) do
    hoy = Wicker.Cuota.inicio_dia(ahora)
    vacio = %{hoy: agregado(), semana: agregado()}

    ruta
    |> lineas(hoy - 6 * @dia)
    |> Enum.reduce(%{}, fn {t, l}, acc ->
      Map.update(acc, l["cliente"], sumar(vacio, t >= hoy, l), &sumar(&1, t >= hoy, l))
    end)
  end

  @doc "Fichas de salida de hoy por cliente."
  def fichas_hoy(ruta, ahora \\ System.os_time(:second)) do
    ruta
    |> lineas(Wicker.Cuota.inicio_dia(ahora))
    |> Enum.reduce(%{}, fn {_, l}, acc ->
      Map.update(
        acc,
        l["cliente"],
        fichas(l["fichas_salida"]),
        &(&1 + fichas(l["fichas_salida"]))
      )
    end)
  end

  defp agregado,
    do: %{peticiones: 0, rechazos: %{}, fichas_entrada: 0, fichas_salida: 0, ultima: nil}

  defp sumar(cuenta, hoy?, l) do
    cuenta = %{cuenta | semana: uno(cuenta.semana, l)}
    if hoy?, do: %{cuenta | hoy: uno(cuenta.hoy, l)}, else: cuenta
  end

  defp uno(a, %{"rechazo" => motivo} = l) when is_binary(motivo),
    do: %{a | rechazos: Map.update(a.rechazos, motivo, 1, &(&1 + 1)), ultima: l["ts"]}

  defp uno(a, l) do
    %{
      a
      | peticiones: a.peticiones + 1,
        fichas_entrada: a.fichas_entrada + fichas(l["fichas_entrada"]),
        fichas_salida: a.fichas_salida + fichas(l["fichas_salida"]),
        ultima: l["ts"]
    }
  end

  defp fichas(n) when is_integer(n) and n > 0, do: n
  defp fichas(_), do: 0

  # {segundo unix, línea} de los clientes desde `desde`. El registro va en orden de llegada.
  defp lineas(ruta, desde) do
    if File.regular?(ruta) do
      ruta
      |> File.stream!()
      |> Stream.flat_map(fn texto ->
        with {:ok, %{"cliente" => c, "ts" => ts} = l} when is_binary(c) <- JSON.decode(texto),
             {:ok, fecha, _} <- DateTime.from_iso8601(ts),
             t when t >= desde <- DateTime.to_unix(fecha) do
          [{t, l}]
        else
          _ -> []
        end
      end)
    else
      []
    end
  end
end
