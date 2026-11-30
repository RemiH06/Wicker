defmodule Wicker.Prueba do
  @moduledoc "Ayudas compartidas por las pruebas."
  import ExUnit.Assertions, only: [flunk: 1]

  @doc "Espera a que haya `n` peticiones formadas en el turno, para fijar el orden de llegada."
  def espera_fila(turno, n, intentos \\ 100) do
    formadas =
      :sys.get_state(turno).filas |> Map.values() |> Enum.map(&:queue.len/1) |> Enum.sum()

    cond do
      formadas == n -> :ok
      intentos == 0 -> flunk("esperaba #{n} en fila, hay #{formadas}")
      true -> Process.sleep(5) && espera_fila(turno, n, intentos - 1)
    end
  end
end
