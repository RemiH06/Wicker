# Release de Wicker: se compila en la imagen de Elixir y corre en Alpine pelón.
# El Alpine de abajo debe ser el mismo que trae la imagen de compilación (ERTS va dentro del release).
FROM elixir:1.18.4-alpine AS compilar
ENV MIX_ENV=prod
WORKDIR /app
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod && mix deps.compile
COPY config config
COPY lib lib
RUN mix release

FROM alpine:3.23
# ca-certificates: llama-swap se alcanza por HTTPS del tailnet.
RUN apk add --no-cache libstdc++ libgcc ncurses-libs openssl ca-certificates \
    && adduser -D -h /app wicker
WORKDIR /app
COPY --from=compilar --chown=wicker /app/_build/prod/rel/wicker ./
RUN mkdir log && chown wicker log
USER wicker
# Sin distribución de Erlang: con ella, quien comparta la red de Docker y saque la cookie de la
# imagen tendría una consola remota. Se depura con `docker logs`.
ENV RELEASE_DISTRIBUTION=none
EXPOSE 8063 8064
CMD ["bin/wicker", "start"]
