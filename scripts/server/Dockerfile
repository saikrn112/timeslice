# The web version of Timeslice. Built on the Linux box by update.sh.
FROM swift:6.2-noble AS build
# Lets update.sh clear out its own old images without touching any other app's on the box.
LABEL app=timeslice-web
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev && rm -rf /var/lib/apt/lists/*
WORKDIR /src
# Downloads in their own layer, so only a change of dependencies needs GitHub to be reachable.
COPY Package.swift .
RUN swift package resolve
COPY . .
RUN swift build -c release --product TimesliceServer
# A build that breaks the rules the other devices follow never becomes an image, so it never goes live.
RUN swift build --product TimesliceSelfTest && TZ=America/Los_Angeles .build/debug/TimesliceSelfTest

FROM swift:6.2-noble-slim
LABEL app=timeslice-web
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-0 ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/.build/release/TimesliceServer /usr/local/bin/
COPY web /web
ARG VERSION=dev
ENV TIMESLICE_VERSION=$VERSION TIMESLICE_WEB_DIR=/web TIMESLICE_DB_PATH=/data/timeslice.db HOME=/data
CMD ["TimesliceServer"]
