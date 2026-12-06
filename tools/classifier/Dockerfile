FROM python:3.11-slim

WORKDIR /app

RUN pip install --no-cache-dir uv

# Install only the runtime dependencies declared in pyproject.toml — the
# project itself is never built/installed (flat layout, hatchling would
# reject it); the service runs from source as tools.classifier.server.
COPY pyproject.toml ./
RUN uv pip install --system --no-cache -r pyproject.toml

# The classifier's imports are package-relative (tools.classifier.*), so the
# image re-creates that layout: the build context is tools/classifier itself,
# copied one level below /app so `python -m tools.classifier.server` resolves.
COPY . /app/tools/classifier/

ENV OMP_WAIT_POLICY=PASSIVE

# Bind loopback by default: the service is unauthenticated (#777). Publishing
# it on 0.0.0.0 requires an explicit `--host 0.0.0.0 --allow-unauthenticated`
# override and a network-level access control in front of it.
#
# Deliberately no `EXPOSE 8765` (#788): the default CMD listens on 127.0.0.1,
# and `EXPOSE` cannot express "loopback only" — it documents a port as
# publishable, which is exactly the reachability the loopback bind denies.
# To expose it anyway, bind 0.0.0.0 with the override above, add a proxy or
# access control in front, and publish the port with `docker run -p` (which
# works without EXPOSE). Docker Desktop on macOS/Windows has no
# `--network host`, so that Linux-only route is not the answer there.
CMD ["python", "-m", "tools.classifier.server", "serve", "--host", "127.0.0.1", "--port", "8765", "--model", "modernbert"]
