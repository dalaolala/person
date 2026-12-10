FROM node:24-bookworm-slim
WORKDIR /app
ENV NODE_ENV=production HOST=0.0.0.0 PORT=3000 DATA_DIR=/data
COPY --chown=node:node package.json server.js backup.js ./
COPY --chown=node:node *.html *.css client.js script.js calendar.js notes.js student.js admin.js ./
RUN mkdir /data /app/backups && chown node:node /data /app/backups
USER node
EXPOSE 3000
HEALTHCHECK --interval=10s --timeout=5s --start-period=15s --retries=6 CMD node -e "fetch('http://127.0.0.1:3000/').then(r=>{if(!r.ok)process.exit(1)}).catch(()=>process.exit(1))"
CMD ["node", "server.js"]
