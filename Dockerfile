# Container image for the API half of the accelerator.
#
# The same image runs locally (docker compose), in CI (smoke-tested on every
# push) and on Azure Container Apps — one artefact, promoted unchanged. The
# frontend has its own image in web/Dockerfile.
#
# Two stages: dependencies are compiled into a virtualenv in the first, and
# only that virtualenv and the application code are copied into the second.
# The runtime image has no compiler, no pip cache and no test suite.

ARG PYTHON_VERSION=3.12

# --- build -------------------------------------------------------------------
FROM python:${PYTHON_VERSION}-slim AS build

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"

# Dependencies before code, so a code-only change reuses this layer.
# api/requirements.txt is the API's runtime set — deliberately without
# matplotlib and pypdf, which only the offline report and extraction use.
COPY api/requirements.txt /tmp/requirements.txt
RUN pip install -r /tmp/requirements.txt

# --- runtime -----------------------------------------------------------------
FROM python:${PYTHON_VERSION}-slim AS runtime

ENV PATH="/opt/venv/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8000

# Unprivileged user: a compromised process cannot write to its own code.
RUN groupadd --system app && useradd --system --gid app --no-create-home app

WORKDIR /app
COPY --from=build /opt/venv /opt/venv

# Only what the API reads at runtime. Client packs and the committed facts
# and commentary are data, not code, but the forecast is meaningless without
# them — they ship inside the image so a deployment is fully reproducible
# from its tag.
COPY src/ src/
COPY api/ api/
COPY clients/ clients/
COPY data/facts/ data/facts/
COPY data/commentary.json data/commentary.json

USER app
EXPOSE 8000

# Used by `docker run` and compose. Container Apps ignores it and uses the
# liveness/readiness probes declared in infra/main.bicep instead.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD python -c "import os,urllib.request; urllib.request.urlopen(f'http://127.0.0.1:{os.environ.get(\"PORT\",\"8000\")}/api/health', timeout=4)"

# One worker per container on purpose: forecasts and the Monte Carlo are
# cached in process memory, and several workers would each compute and hold
# their own copy. Horizontal scale comes from replicas, not workers.
# --proxy-headers because Container Apps terminates TLS in front of us.
CMD ["sh", "-c", "exec uvicorn api.main:app --host 0.0.0.0 --port ${PORT} --proxy-headers --forwarded-allow-ips='*'"]
