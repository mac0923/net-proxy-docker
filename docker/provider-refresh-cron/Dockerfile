FROM alpine:3.24.4

RUN apk add --no-cache bash curl tzdata

WORKDIR /workspace

CMD ["sh", "-c", "(sleep 2 && bash /workspace/scripts/provider-refresh.sh || true) & exec crond -f -l 8"]
