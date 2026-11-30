import Config

config :wicker,
  llama_swap: System.get_env("WICKER_LLAMA_SWAP", "http://127.0.0.1:8090"),
  # Llave de llama-swap. Sin ella, Wicker reenvía la cabecera Authorization del cliente.
  llave: System.get_env("WICKER_LLAMA_SWAP_LLAVE"),
  registro: System.get_env("WICKER_REGISTRO", "log/uso.jsonl")
