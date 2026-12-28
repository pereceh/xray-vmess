FROM teddysun/xray:latest

RUN apk add --no-cache nginx openssl \
    && mkdir -p /tmp/app /var/log/nginx \
    && chmod 777 /tmp/app /var/log/nginx

COPY entrypoint.sh /entrypoint.sh
RUN sed -i 's/\r$//' /entrypoint.sh && chmod 755 /entrypoint.sh

EXPOSE 8080

ENTRYPOINT ["/entrypoint.sh"]
CMD []
