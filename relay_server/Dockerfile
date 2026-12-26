# Build stage: compile TypeScript. No runtime dependencies exist, so the final image
# contains only Node and the compiled JavaScript.
FROM node:22-slim AS build
WORKDIR /src
COPY package.json package-lock.json* tsconfig.json ./
RUN npm install --no-audit --no-fund
COPY src ./src
RUN npx tsc -p tsconfig.json

FROM node:22-slim
ENV NODE_ENV=production
RUN useradd --system --create-home --home-dir /data --shell /usr/sbin/nologin wcrelay
WORKDIR /app
COPY --from=build /src/dist ./dist
COPY package.json ./
USER wcrelay
VOLUME ["/data"]
EXPOSE 8787
# Listens on all container interfaces; publish the port on loopback only
# (-p 127.0.0.1:8787:8787) and put a TLS proxy in front.
CMD ["node", "dist/main.js", "serve", "--host", "0.0.0.0", "--port", "8787", "--db", "/data/relay.db", "--trust-proxy"]
HEALTHCHECK --interval=30s --timeout=5s CMD node -e "fetch('http://127.0.0.1:8787/v1/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"
