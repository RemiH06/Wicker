import Config

config :wicker,
  llama_swap: System.get_env("WICKER_LLAMA_SWAP", "http://127.0.0.1:8090"),
  # Llave de llama-swap. Sin ella, Wicker reenvía la cabecera Authorization del cliente.
  llave: System.get_env("WICKER_LLAMA_SWAP_LLAVE"),
  registro: System.get_env("WICKER_REGISTRO", "log/uso.jsonl"),
  # Ventana de gracia del turno (ver Wicker.Turno). 0 la apaga.
  gracia_ms: String.to_integer(System.get_env("WICKER_GRACIA_MS", "300")),
  # Tope de fichas de salida por nivel (RF-03). 1024 fichas son ~30 s de Qwen en `media`.
  topes: [bajo: String.to_integer(System.get_env("WICKER_TOPE_BAJO", "1024"))],
  # Lista blanca de la entrada baja, separada por comas (RF-05). `principal` sigue a la marcha
  # (Bonsai en `alta`, Qwen en `media`), igual que los Bakers: casi siempre está cargado.
  modelos: [
    bajo: String.split(System.get_env("WICKER_MODELOS_BAJO", "principal"), ",", trim: true)
  ],
  # Lo más que espera un bajo en la fila antes del 503 (RF-04).
  esperas_ms: [bajo: String.to_integer(System.get_env("WICKER_ESPERA_BAJO_S", "120")) * 1000]
