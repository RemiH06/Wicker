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

  @doc "Una ruta temporal que se borra al terminar la prueba."
  def temporal(extension) do
    # Aleatorio y no `unique_integer`: ese se repite entre corridas.
    nombre = Base.url_encode64(:crypto.strong_rand_bytes(9))
    ruta = Path.join(System.tmp_dir!(), "wicker-#{nombre}#{extension}")
    ExUnit.Callbacks.on_exit(fn -> File.rm(ruta) end)
    ruta
  end

  @doc "Escribe la lista al archivo de clientes y levanta un Wicker.Clientes sobre él."
  def clientes_en_archivo(lista) do
    ruta = temporal(".json")
    File.write!(ruta, JSON.encode!(lista))
    nombre = :"clientes #{Path.basename(ruta)}"
    ExUnit.Callbacks.start_supervised!({Wicker.Clientes, ruta: ruta, name: nombre}, id: nombre)
    nombre
  end
end
