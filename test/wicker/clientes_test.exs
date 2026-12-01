defmodule Wicker.ClientesTest do
  use ExUnit.Case, async: true

  alias Wicker.Clientes

  @sha Clientes.hash("llave")

  defp leer(contenido) do
    ruta = Path.join(System.tmp_dir!(), "clientes-#{System.unique_integer([:positive])}.json")
    File.write!(ruta, JSON.encode!(contenido))
    on_exit(fn -> File.rm(ruta) end)
    Clientes.leer!(ruta)
  end

  test "indexa por el hash de la llave, con cuotas opcionales" do
    otro = Clientes.hash("otra")

    assert leer([
             %{nombre: "a", nivel: "alto", sha256: @sha},
             %{nombre: "b", nivel: "bajo", sha256: otro, por_minuto: 5, fichas_dia: 1000}
           ]) == %{
             @sha => %{nombre: "a", nivel: :alto, por_minuto: nil, fichas_dia: nil},
             otro => %{nombre: "b", nivel: :bajo, por_minuto: 5, fichas_dia: 1000}
           }
  end

  test "revienta con un archivo que no cuadra en vez de arrancar a medias" do
    bien = %{nombre: "a", nivel: "alto", sha256: @sha}

    for {malo, motivo} <- [
          {%{bien | nivel: "jefe"}, ~r/nivel/},
          {%{bien | sha256: "llave-en-claro"}, ~r/sha256/},
          {Map.put(bien, :fichas_dia, 0), ~r/fichas_dia/},
          {Map.put(bien, :fichas_por_dia, 10), ~r/desconocidos/},
          {Map.delete(bien, :nivel), ~r/lleva/}
        ] do
      assert_raise ArgumentError, motivo, fn -> leer([malo]) end
    end

    assert_raise ArgumentError, ~r/nombre repetido/, fn ->
      leer([bien, %{bien | sha256: Clientes.hash("otra")}])
    end

    assert_raise ArgumentError, ~r/sha256 repetido/, fn -> leer([bien, %{bien | nombre: "b"}]) end
    assert_raise ArgumentError, ~r/lista/, fn -> leer(%{clientes: []}) end
  end
end
