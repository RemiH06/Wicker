defmodule Wicker.Clientes do
  @moduledoc """
  Clientes y sus llaves (RF-01). El archivo vive fuera del repo y guarda el SHA-256 de cada
  llave, nunca la llave. Es una lista JSON:

      [{"nombre": "baker", "nivel": "alto", "sha256": "<64 hex>"},
       {"nombre": "webui", "nivel": "bajo", "sha256": "<64 hex>",
        "por_minuto": 20, "fichas_dia": 200000}]

  Las cuotas (RF-06) son opcionales: sin ellas no hay límite.
  Una llave nueva: `k=$(openssl rand -hex 32); printf %s "$k" | sha256sum`.

  SHA-256 sin sal basta porque las llaves son aleatorias de 256 bits: no hay diccionario que
  probar. Buscar por hash tampoco filtra nada por tiempos: comparar hashes no dice nada de la llave.
  """

  @campos ~w(nombre nivel sha256 por_minuto fichas_dia)

  @doc "Lee el archivo y devuelve un mapa de hash a cliente. Revienta si algo no cuadra."
  def leer!(ruta), do: ruta |> File.read!() |> JSON.decode!() |> validar!()

  def hash(llave), do: :crypto.hash(:sha256, llave) |> Base.encode16(case: :lower)

  defp validar!(lista) when is_list(lista) do
    clientes = Enum.map(lista, &cliente!/1)

    duplicado = fn campo ->
      clientes |> Enum.frequencies_by(& &1[campo]) |> Enum.find(&(elem(&1, 1) > 1))
    end

    for campo <- [:nombre, :sha256],
        d = duplicado.(campo),
        do:
          raise(
            ArgumentError,
            "clientes: #{campo} repetido (#{if campo == :nombre, do: elem(d, 0), else: "una llave"})"
          )

    Map.new(clientes, &{&1.sha256, Map.delete(&1, :sha256)})
  end

  defp validar!(_), do: raise(ArgumentError, "clientes: el archivo debe ser una lista JSON")

  defp cliente!(%{"nombre" => nombre, "nivel" => nivel, "sha256" => sha} = c)
       when is_binary(nombre) and nombre != "" do
    sobran = Map.keys(c) -- @campos
    niveles = Enum.map(Wicker.Turno.niveles(), &Atom.to_string/1)

    cond do
      sobran != [] ->
        raise ArgumentError, "clientes: #{nombre} trae campos desconocidos #{inspect(sobran)}"

      nivel not in niveles ->
        raise ArgumentError, "clientes: #{nombre} tiene nivel #{inspect(nivel)}"

      not (is_binary(sha) and sha =~ ~r/\A[0-9a-f]{64}\z/) ->
        raise ArgumentError, "clientes: #{nombre} sin sha256 válido"

      true ->
        %{
          nombre: nombre,
          nivel: String.to_existing_atom(nivel),
          sha256: sha,
          por_minuto: limite!(c, "por_minuto"),
          fichas_dia: limite!(c, "fichas_dia")
        }
    end
  end

  defp cliente!(_),
    do: raise(ArgumentError, "clientes: cada cliente lleva nombre, nivel y sha256")

  defp limite!(c, campo) do
    case c[campo] do
      nil -> nil
      n when is_integer(n) and n > 0 -> n
      _ -> raise ArgumentError, "clientes: #{c["nombre"]}.#{campo} debe ser un entero positivo"
    end
  end
end
