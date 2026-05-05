FROM openresty/openresty:1.25.3.2-alpine

# opm requires perl; install it first, then fetch lua-resty-prometheus
RUN apk add --no-cache perl curl && opm get knyar/nginx-lua-prometheus

# Create directories
RUN mkdir -p /usr/local/openresty/nginx/lua/scripts \
             /usr/local/openresty/nginx/conf.d \
             /var/run/openresty

# Copy nginx config
COPY nginx.conf /usr/local/openresty/nginx/conf/nginx.conf

# Copy gateway locations config
COPY conf.d/gateway.conf /usr/local/openresty/nginx/conf.d/gateway.conf

# Copy Lua modules
COPY lua/ /usr/local/openresty/nginx/lua/

EXPOSE 8080

CMD ["openresty", "-g", "daemon off;"]
