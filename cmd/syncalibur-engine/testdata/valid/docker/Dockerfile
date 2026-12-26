# syntax=docker/dockerfile:1
FROM alpine:3.20 AS build
RUN apk add --no-cache \
    # a comment in between
    curl \

    git
RUN <<EOT sh
  set -e
  echo "it's not an instruction"
EOT
COPY <<-"A" <<B /etc/
	one
	A
two
B
onbuild run echo hi
CMD ["sh"]
