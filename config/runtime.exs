import Config

config :wicker,
  llama_swap: System.get_env("WICKER_LLAMA_SWAP", "http://127.0.0.1:8090"),
  # Llave de llama-swap. Sin ella, Wicker reenvía la cabecera Authorization del cliente.
  llave: System.get_env("WICKER_LLAMA_SWAP_LLAVE"),
  # Archivo de clientes y sus llaves (RF-01, ver Wicker.Clientes). Va junto con la llave de arriba.
  clientes: System.get_env("WICKER_CLIENTES"),
  # Servicio de Doll (`doll servir`) para los clientes con floppy (Wicker.Floppy, RF-10). Sin él,
  # esos clientes reciben 503.
  doll: System.get_env("WICKER_DOLL"),
  registro: System.get_env("WICKER_REGISTRO", "log/uso.jsonl"),
  # Bearer del puerto de administración (ver Wicker.Admin). Sin ella, ese puerto no se abre.
  admin_llave: System.get_env("WICKER_ADMIN_LLAVE"),
  # Página de entrega (Wicker.Entrega): el equipo de Access (`<algo>.cloudflareaccess.com`), el
  # AUD de la app de Access que la protege y la base de la API que se le da al cliente
  # (`https://<hostname de la API>/v1`). Van las tres o ninguna; sin ellas, el puerto no se abre.
  entrega: [
    equipo: System.get_env("WICKER_ENTREGA_EQUIPO"),
    aud: System.get_env("WICKER_ENTREGA_AUD"),
    api: System.get_env("WICKER_ENTREGA_API")
  ],
  # Ventana de gracia del turno (ver Wicker.Turno). 0 la apaga.
  gracia_ms: String.to_integer(System.get_env("WICKER_GRACIA_MS", "300")),
  # Cuánto espera un bajo antes de que un nivel medio sin pausas le ceda un turno (ver Wicker.Turno).
  # Más un turno medio (~53 s) debe caber en WICKER_ESPERA_BAJO_S.
  paciencia_ms: String.to_integer(System.get_env("WICKER_PACIENCIA_S", "20")) * 1000,
  # Tope de fichas de salida por nivel (RF-03). 1024 fichas son ~30 s de Qwen en `media`.
  topes: [bajo: String.to_integer(System.get_env("WICKER_TOPE_BAJO", "1024"))],
  # Lista blanca de la entrada baja, separada por comas (RF-05). `principal` sigue a la marcha
  # (Bonsai en `alta`, Qwen en `media`), igual que los Bakers: casi siempre está cargado.
  # `polymath` (Qwen abliterado, decidido 2026-11-30) también sigue a la marcha, pero no es lo
  # que usan los Bakers: cargarlo con la GPU vacía le cuesta a Remi una recarga de Bonsai.
  # Todo modelo de esta lista debe estar fijado en cada perfil de llama-swap; si no, en
  # `ninguna` se cargaría igual.
  modelos: [
    bajo:
      String.split(System.get_env("WICKER_MODELOS_BAJO", "principal,polymath"), ",", trim: true)
  ],
  # Relevos de la entrada baja, `marcha:modelo=relevo` separados por comas: con el relevo cargado en
  # esa marcha, atiende él en vez de dar 503. `vision` es el mismo Qwen con su proyector de imágenes.
  # Solo en `alta`, donde sobra VRAM: en `media` el vigilante va a descargar Bonsai (usarlo lo
  # retrasaría) y `vision` ocupa más que Qwen.
  relevos: [
    bajo:
      for r <-
            "WICKER_RELEVO_BAJO"
            |> System.get_env("alta:principal=qwen,alta:principal=vision")
            |> String.split(",", trim: true) do
        [marcha, modelo, relevo] = String.split(r, [":", "="])
        {marcha, modelo, relevo}
      end
  ],
  # Lo más que espera un bajo en la fila antes del 503 (RF-04).
  esperas_ms: [bajo: String.to_integer(System.get_env("WICKER_ESPERA_BAJO_S", "120")) * 1000],
  # Adaptador de Telegram (Wicker.Telegram, RF-09). Sin token no arranca. La llave es la de un
  # cliente bajo de WICKER_CLIENTES; los permitidos, IDs de usuario de Telegram separados por comas.
  # La API por defecto es la entrada baja del mismo contenedor.
  telegram: [
    token: System.get_env("WICKER_TELEGRAM_TOKEN"),
    llave: System.get_env("WICKER_TELEGRAM_LLAVE"),
    permitidos: System.get_env("WICKER_TELEGRAM_PERMITIDOS"),
    modelo: System.get_env("WICKER_TELEGRAM_MODELO", "principal"),
    api: System.get_env("WICKER_TELEGRAM_API", "http://127.0.0.1:8064/v1")
  ]
