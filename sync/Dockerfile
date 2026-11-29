FROM oven/bun:1-alpine

WORKDIR /app
ENV NODE_ENV=production

COPY package.json bun.lock ./
RUN bun install --frozen-lockfile --production

COPY src ./src
COPY sql ./sql

CMD ["bun", "src/main.ts"]
