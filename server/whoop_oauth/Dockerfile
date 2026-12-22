FROM python:3.13-slim
RUN useradd --uid 10001 --create-home broker
WORKDIR /app
COPY broker.py main.py ./
RUN mkdir /data && chown broker:broker /data && chmod 700 /data
USER broker
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
# Local only: publish with -p 127.0.0.1:8787:8787, never an unrestricted -p.
CMD ["python", "main.py", "--data-dir", "/data", "--bind", "0.0.0.0"]
