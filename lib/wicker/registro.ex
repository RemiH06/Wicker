defmodule Wicker.Registro do
  @moduledoc """
  Una línea JSON por petición (RF-07). Solo etiquetas y números: el contenido
  de los mensajes nunca llega aquí.
  """

  def anotar(ruta, campos) do
    ts = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    File.mkdir_p!(Path.dirname(ruta))
    File.write!(ruta, [JSON.encode!(Map.put(campos, :ts, ts)), ?\n], [:append])
  end
end
