FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin tenantop && pip install --no-cache-dir kopf==1.45.2 kubernetes==37.0.3
COPY src/ /app/
WORKDIR /app
USER 10001:10001
# --standalone: single replica, no KopfPeering CRD needed. Liveness endpoint for the probe.
ENTRYPOINT ["kopf", "run", "--standalone", "--liveness=http://0.0.0.0:8080/healthz", "/app/operator.py"]
