FROM node:20-alpine
WORKDIR /app
COPY package.json server.js ./
RUN mkdir -p data
ENV PORT=4000 DATA_FILE=/app/data/registry.json
EXPOSE 4000
CMD ["node", "server.js"]
