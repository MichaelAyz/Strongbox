FROM debian:stable-slim

# Install system dependencies
RUN apt-get update && apt-get install -y \
    bash \
    curl \
    socat \
    jq \
    openssl \
    python3 \
    python3-yaml \
    postgresql-client \
    argon2 \
    && rm -rf /var/lib/apt/lists/*

# Create app directory
WORKDIR /app

# Copy codebase
COPY bin/ bin/
COPY lib/ lib/
COPY config.yaml config.yaml

# Set executable permissions
RUN chmod +x bin/strongbox bin/strongbox-verify lib/*.sh

# Expose HTTP port
EXPOSE 8200

# Set entrypoint
ENTRYPOINT ["/bin/bash", "bin/strongbox"]
