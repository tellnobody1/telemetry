FROM caddy:2.11.9-alpine
COPY deploy/Caddyfile /etc/caddy/Caddyfile
COPY web/dist/ /srv/
USER 1000:1000
EXPOSE 8090
