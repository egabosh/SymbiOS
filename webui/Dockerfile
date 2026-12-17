FROM python:3-slim

RUN addgroup --system --gid 10000 symbios && \
    adduser --system --uid 10000 --ingroup symbios symbios && \
    usermod -a -G adm symbios && \
    usermod -d /app symbios

WORKDIR /app

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl \
    procps \
    ldap-utils \
    openssl \
    && rm -rf /var/lib/apt/lists/*

COPY webui/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY webui/ .
RUN mkdir -p /log /config && chown -R symbios:symbios /app /log /config

USER symbios
# Two listeners: 8080 = host-local break-glass (passwordless for trusted host
# sources only), 8082 = LAN emergency access (always password required).
# Keep in sync with webui/main/middleware.py (LAN_EMERGENCY_PORT) and the port
# publishes in base-services/symbios-ui.yml.
EXPOSE 8080 8082
ENTRYPOINT ["sh", "-c", "exec gunicorn webui.asgi:application -k uvicorn.workers.UvicornWorker --bind [::]:8080 --bind [::]:8082 --timeout 3600 --graceful-timeout 60 --max-requests 1000 --max-requests-jitter 200"]
