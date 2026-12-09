FROM python:3.15.2-slim-trixie

COPY --from=ghcr.io/astral-sh/uv:0.11.26 /uv /uvx /bin/

RUN apt-get update \
    && apt-get install -y --no-install-recommends git curl build-essential\
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL https://pixi.sh/install.sh | sh

# Keeps Python from buffering stdout and stderr to avoid situations where
# the application crashes without emitting any logs due to buffering.
ENV PYTHONUNBUFFERED=1

ENV PATH="/app/scripts:/app/.pixi/envs/default/bin:/root/.pixi/bin:${PATH}"

RUN --mount=type=cache,target=/root/.cache/rattler \
    --mount=type=cache,target=/root/.cache/pixi \
    --mount=type=bind,source=pixi.toml,target=pixi.toml \
    --mount=type=bind,source=pixi.lock,target=pixi.lock \
    pixi install --locked

WORKDIR /app

COPY . .

RUN --mount=type=cache,target=/root/.cache/rattler \
    --mount=type=cache,target=/root/.cache/pixi \
    pixi install --locked

RUN ls