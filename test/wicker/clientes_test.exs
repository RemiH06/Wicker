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

  test "indexa por el hash de la llave, con cuotas y floppy opcionales" do
    otro = Clientes.hash("otra")

    assert leer([
             %{nombre: "a", nivel: "alto", sha256: @sha},
             %{
               nombre: "b",
               nivel: "bajo",
               sha256: otro,
               por_minuto: 5,
               fichas_dia: 1000,
               floppy: "docs-iro"
             }
           ]) == %{
             @sha => %{nombre: "a", nivel: :alto, por_minuto: nil, fichas_dia: nil, floppy: nil},
             otro => %{
               nombre: "b",
               nivel: :bajo,
               por_minuto: 5,
               fichas_dia: 1000,
               floppy: "docs-iro"
             }
           }
  end

  test "revienta con un archivo que no cuadra en vez de arrancar a medias" do
    bien = %{nombre: "a", nivel: "alto", sha256: @sha}

    for {malo, motivo} <- [
          {%{bien | nivel: "jefe"}, ~r/nivel/},
          {%{bien | sha256: "llave-en-claro"}, ~r/sha256/},
          {Map.put(bien, :fichas_dia, 0), ~r/fichas_dia/},
          {Map.put(bien, :fichas_por_dia, 10), ~r/desconocidos/},
          # Un floppy mal escrito no puede quedar como cliente sin floppy: sería chat libre.
          {Map.put(bien, :flopy, "docs"), ~r/desconocidos/},
          {Map.put(bien, :floppy, ""), ~r/floppy/},
          {Map.put(bien, :floppy, "../boveda"), ~r/floppy/},
          {Map.put(bien, :floppy, ["docs"]), ~r/floppy/},
          {Map.delete(bien, :nivel), ~r/lleva/}
        ] do
      assert_raise ArgumentError, motivo, fn -> leer([malo]) end
    end

    assert_raise ArgumentError, ~r/nombre repetido/, fn ->
      leer([bien, %{bien | sha256: Clientes.hash("otra")}])
    end

    assert_raise ArgumentError, ~r/sha256 repetido/, fn -> leer([bien, %{bien | nombre: "b"}]) end
    assert_raise ArgumentError, ~r/lista/, fn -> leer(%{clientes: []}) end
    assert_raise ArgumentError, ~r/nombre/, fn -> leer([%{bien | nombre: "con espacio"}]) end
  end

  describe "en vivo" do
    setup do
      cs = Wicker.Prueba.clientes_en_archivo([%{nombre: "a", nivel: "alto", sha256: @sha}])
      {:ok, cs: cs, ruta: :sys.get_state(cs).ruta}
    end

    test "crear, cambiar y revocar cambian la tabla y el archivo a la vez", %{cs: cs, ruta: ruta} do
      {:ok, llave, c} =
        Clientes.crear(cs, %{"nombre" => "b", "nivel" => "bajo", "por_minuto" => 5})

      assert llave =~ ~r/\A[0-9a-f]{64}\z/
      assert c == %{nombre: "b", nivel: :bajo, por_minuto: 5, fichas_dia: nil, floppy: nil}
      assert Clientes.buscar(cs, llave) == c
      # El archivo guarda el hash, nunca la llave.
      refute File.read!(ruta) =~ llave

      {:ok, c} = Clientes.cambiar(cs, "b", %{"por_minuto" => nil, "floppy" => "docs"})
      assert c == %{nombre: "b", nivel: :bajo, por_minuto: nil, fichas_dia: nil, floppy: "docs"}

      # Cambiar otra cosa no suelta el floppy, ni en memoria ni en el archivo.
      {:ok, c} = Clientes.cambiar(cs, "b", %{"fichas_dia" => 100})
      assert c == %{nombre: "b", nivel: :bajo, por_minuto: nil, fichas_dia: 100, floppy: "docs"}
      assert Clientes.leer!(ruta)[Clientes.hash(llave)] == c

      assert Clientes.revocar(cs, "b") == :ok
      assert Clientes.buscar(cs, llave) == nil
      assert Clientes.leer!(ruta) |> Map.values() |> Enum.map(& &1.nombre) == ["a"]
      assert Clientes.revocar(cs, "b") == {:error, :no_existe}
    end

    test "un cambio inválido no toca ni la tabla ni el archivo", %{cs: cs, ruta: ruta} do
      antes = File.read!(ruta)

      assert {:error, m} = Clientes.crear(cs, %{"nombre" => "a", "nivel" => "bajo"})
      assert m =~ "repetido"
      assert {:error, _} = Clientes.crear(cs, %{"nombre" => "B!", "nivel" => "bajo"})
      assert {:error, _} = Clientes.crear(cs, %{"nombre" => "c", "nivel" => "jefe"})
      assert {:error, _} = Clientes.cambiar(cs, "a", %{"fichas_dia" => -1})
      assert {:error, _} = Clientes.cambiar(cs, "a", %{"floppy" => "a/b"})
      assert {:error, _} = Clientes.cambiar(cs, "a", %{"nombre" => "z"})
      assert {:error, _} = Clientes.cambiar(cs, "a", %{"sha256" => Clientes.hash("mia")})

      assert File.read!(ruta) == antes

      assert Clientes.listar(cs) == [
               %{nombre: "a", nivel: :alto, por_minuto: nil, fichas_dia: nil, floppy: nil}
             ]
    end
  end
end
